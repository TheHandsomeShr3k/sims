#!/usr/bin/env python3
"""Check that the production file reader keeps memory bounded on large inputs."""
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SIZE = 512 * 1024 * 1024
PROBE = r'''
import Foundation
import CryptoKit
import Darwin

@main struct Probe {
    static func main() throws {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: CommandLine.arguments[1]))
        defer { try? handle.close() }
        var hash = SHA256()
        var bytes = 0
        try forEachFileChunk(handle) { chunk in
            hash.update(data: chunk)
            bytes += chunk.count
        }
        let mapped = try mapRegularFileReadOnly(URL(fileURLWithPath: CommandLine.arguments[1]))
        let edges = [mapped[0], mapped[mapped.count / 2], mapped[mapped.count - 1]]
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw POSIXError(.EIO) }
        let result: [String: Any] = ["bytes": bytes, "peak_memory_bytes": usage.ru_maxrss,
                                    "sha256": hash.finalize().map { String(format: "%02x", $0) }.joined(),
                                    "mapped_bytes": mapped.count, "mapped_edges": edges]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
    }
}
'''

with tempfile.TemporaryDirectory(prefix="sims-stream-test-") as temporary:
    folder = Path(temporary)
    fixture = folder / "large-input"
    with fixture.open("wb") as stream:
        stream.truncate(SIZE)
        stream.seek(0)
        stream.write(b"A")
        stream.seek(SIZE // 2)
        stream.write(b"B")
        stream.seek(SIZE - 1)
        stream.write(b"C")
    source = folder / "Probe.swift"
    source.write_text(PROBE)
    executable = folder / "probe"
    subprocess.run(["swiftc", "-O", "-parse-as-library", str(ROOT / "Sources/PortCore/FileChunks.swift"),
                    str(source), "-o", str(executable)], check=True)
    result = json.loads(subprocess.check_output([str(executable), str(fixture)], text=True))
    expected = hashlib.sha256()
    for index in range(SIZE // (1024 * 1024)):
        chunk = bytearray(1024 * 1024)
        if index == 0:
            chunk[0] = ord("A")
        if index == SIZE // (2 * 1024 * 1024):
            chunk[0] = ord("B")
        if index == SIZE // (1024 * 1024) - 1:
            chunk[-1] = ord("C")
        expected.update(chunk)
    assert result["bytes"] == SIZE and result["sha256"] == expected.hexdigest(), result
    assert result["mapped_bytes"] == SIZE and result["mapped_edges"] == [65, 66, 67], result
    assert result["peak_memory_bytes"] < 128 * 1024 * 1024, result
    print(json.dumps(result, indent=2))

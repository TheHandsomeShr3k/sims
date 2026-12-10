import Foundation
import Testing
@testable import PortCore

@Suite("Native bundle inspection and safe export")
struct PortPackagingTests {
    private func makeSUT() -> PortEngine { PortEngine() }

    @Test("Desktop executables cannot be exported by merely renaming them")
    func macOSExportIsRejected() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let app = try fixture.app(platform: 1)
        let sut = makeSUT()
        let inspection = try await sut.inspect(app: app)
        #expect(inspection.platform == "macOS")
        #expect(!inspection.isDeviceIOS)
        let output = fixture.root.appending(path: "desktop.ipa")
        await #expect(throws: PortError.self) {
            try await sut.export(app: app, to: output, onProgress: { _ in })
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test("Simulator executables are distinguished from device builds")
    func simulatorIsNotADeviceBuild() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let app = try fixture.app(platform: 7)
        let result = try await makeSUT().inspect(app: app)
        #expect(result.platform == "iOS-Simulator")
        #expect(!result.isDeviceIOS)
    }

    @Test("Info.plist cannot point the executable outside the selected app")
    func executableTraversalIsRejected() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let app = try fixture.app(executableName: "../outside")
        await #expect(throws: PortError.self) { try await makeSUT().inspect(app: app) }
    }

    @Test("External symlinks are refused before any export work")
    func escapingSymlinkIsRejected() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        let outside = fixture.root.appending(path: "outside.txt")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: app.appending(path: "escape"), withDestinationURL: outside)
        await #expect(throws: PortError.self) { try await makeSUT().inspect(app: app) }
    }

    @Test("Malformed load-command bounds fail without reading outside the file")
    func damagedMachOIsRejected() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        var damaged = fixture.minimalMachO(platform: 2)
        damaged.replaceSubrange(36..<40, with: [0xFF, 0xFF, 0xFF, 0x7F])
        try damaged.write(to: app.appending(path: "Fixture"))
        await #expect(throws: PortError.self) { try await makeSUT().inspect(app: app) }
    }

    @Test("An existing destination is preserved exactly")
    func exportNeverOverwritesAnExistingFile() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        let destination = fixture.root.appending(path: "existing.ipa")
        let original = Data("preserve me".utf8)
        try original.write(to: destination)
        await #expect(throws: PortError.self) {
            try await makeSUT().export(app: app, to: destination, onProgress: { _ in })
        }
        #expect(try Data(contentsOf: destination) == original)
    }

    @Test("Local packs report Delta presence without guessing ownership")
    func packInventoryChecksDeltaDirectories() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for path in ["EP01", "SP12", "GP03", "Delta/EP01", "Unknown"] {
            try FileManager.default.createDirectory(at: fixture.root.appending(path: path), withIntermediateDirectories: true)
        }
        let packs = try await makeSUT().scanPacks(at: fixture.root)
        #expect(packs.map(\.id) == ["EP01", "GP03", "SP12"])
        #expect(packs.filter(\.hasDelta).map(\.id) == ["EP01"])
    }

    @Test("A packs folder can use Delta beside it")
    func packInventoryAcceptsSiblingDelta() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for path in ["The Sims 4 Packs/EP01", "Delta/EP01"] {
            try FileManager.default.createDirectory(at: fixture.root.appending(path: path), withIntermediateDirectories: true)
        }
        let sut = makeSUT()
        let selectedContainer = try await sut.scanPacks(at: fixture.root)
        let selectedPacks = try await sut.scanPacks(at: fixture.root.appending(path: "The Sims 4 Packs"))
        #expect(selectedContainer.map(\.hasDelta) == [true])
        #expect(selectedPacks.map(\.hasDelta) == [true])
    }

    @Test("The main executable must have executable permissions")
    func missingExecutePermissionBlocksExport() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: app.appending(path: "Fixture").path)
        let sut = makeSUT()
        let inspection = try await sut.inspect(app: app)
        #expect(inspection.issues.contains { $0.contains("Ausführungsberechtigung") })
        await #expect(throws: PortError.self) {
            try await sut.export(app: app, to: fixture.root.appending(path: "refused.ipa"), onProgress: { _ in })
        }
    }

    @Test("A compiled iOS fixture exports intact, unsigned, without changing its source", .timeLimit(.minutes(1)))
    func exportVerifiesArchiveAndPreservesSource() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let app = try fixture.app(name: "Fixture with spaces.app")
        let cSource = fixture.root.appending(path: "fixture.c")
        try Data("int main(void) { return 0; }\n".utf8).write(to: cSource)
        let sdk = try fixture.run("/usr/bin/xcrun", ["--sdk", "iphoneos", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try fixture.run("/usr/bin/xcrun", ["--sdk", "iphoneos", "clang", "-target", "arm64-apple-ios14.0", "-isysroot", sdk,
                                               "-nostdlib", "-lSystem", "-Wl,-e,_main", cSource.path, "-o", app.appending(path: "Fixture").path])
        _ = try fixture.run("/usr/bin/codesign", ["--force", "--sign", "-", app.appending(path: "Fixture").path])
        try Data("a test provisioning receipt".utf8).write(to: app.appending(path: "embedded.mobileprovision"))
        let resource = Data("untouched fixture resource".utf8)
        try resource.write(to: app.appending(path: "Resource.txt"))
        try Data("Dansk: læs mig".utf8).write(to: app.appending(path: "Læsmig.txt"))
        try Data("Türkçe içerik".utf8).write(to: app.appending(path: "Türkçe.txt"))
        try FileManager.default.createSymbolicLink(atPath: app.appending(path: "Resource-link.txt").path, withDestinationPath: "Resource.txt")
        let sourceBinary = try Data(contentsOf: app.appending(path: "Fixture"))
        let sut = makeSUT()
        let before = try await sut.inspect(app: app)
        #expect(before.hasSignature)
        #expect(before.isDeviceIOS)

        let output = fixture.root.appending(path: "Output with spaces.ipa")
        let events = ExportEventRecorder()
        let returned = try await sut.export(app: app, to: output, onProgress: { events.record($0) })
        let reported = events.snapshot()
        let packing = try #require(reported.firstIndex { $0.stage == "Verpacken" })
        let verifying = try #require(reported.firstIndex { $0.stage == "Verifizieren" })
        #expect(packing < verifying)
        #expect(reported[packing].completedBytes == nil && reported[packing].totalBytes == nil)
        #expect(reported.dropFirst(verifying).allSatisfy { $0.stage != "Verpacken" })
        #expect(reported.last?.stage == "Fertig")
        #expect(reported.filter { $0.stage == "Verpacken" }.allSatisfy { $0.totalBytes == nil })
        #expect(returned.lastPathComponent == output.lastPathComponent)
        #expect(try Data(contentsOf: app.appending(path: "Fixture")) == sourceBinary)
        #expect(FileManager.default.fileExists(atPath: app.appending(path: "embedded.mobileprovision").path))
        let unpacked = fixture.root.appending(path: "unpacked")
        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: false)
        _ = try fixture.run("/usr/bin/unzip", ["-qq", output.path, "-d", unpacked.path])
        let exportedApp = unpacked.appending(path: "Payload/Fixture with spaces.app")
        let after = try await sut.inspect(app: exportedApp)
        #expect(after.isDeviceIOS)
        #expect(!after.hasSignature)
        #expect(try Data(contentsOf: exportedApp.appending(path: "Resource.txt")) == resource)
        #expect(try String(contentsOf: exportedApp.appending(path: "Læsmig.txt"), encoding: .utf8) == "Dansk: læs mig")
        #expect(try String(contentsOf: exportedApp.appending(path: "Türkçe.txt"), encoding: .utf8) == "Türkçe içerik")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: exportedApp.appending(path: "Resource-link.txt").path) == "Resource.txt")
        let mode = try FileManager.default.attributesOfItem(atPath: exportedApp.appending(path: "Fixture").path)[.posixPermissions] as? NSNumber
        #expect((mode?.intValue ?? 0) & 0o111 != 0)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).filter { $0.hasPrefix(".porttoios-") }
        #expect(leftovers.isEmpty)
    }

    @Test("Cancellation at packaging start stops before verification", .timeLimit(.minutes(1)))
    func cancellationAtPackagingStartStopsBeforeVerification() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        let output = fixture.root.appending(path: "cancelled.ipa")
        let events = ExportEventRecorder()
        let sut = makeSUT()
        let task = Task {
            try await sut.export(app: app, to: output) { event in
                events.record(event)
                if event.stage == "Verpacken" {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        let reported = events.snapshot()
        #expect(reported.contains { $0.stage == "Verpacken" })
        #expect(!reported.contains { $0.stage == "Verifizieren" || $0.stage == "Fertig" })
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).allSatisfy { !$0.hasPrefix(".porttoios-") })
    }
}

final class ExportEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ExportEvent] = []
    func record(_ event: ExportEvent) { lock.withLock { events.append(event) } }
    func snapshot() -> [ExportEvent] { lock.withLock { events } }
}

private struct Fixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "PortToIosTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func app(name: String = "Fixture.app", platform: UInt32 = 2, executableName: String = "Fixture") throws -> URL {
        let app = root.appending(path: name)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        let plist: [String: Any] = ["CFBundleIdentifier": "test.porttoios.fixture", "CFBundleName": "Fixture",
                                    "CFBundleShortVersionString": "1.0", "CFBundleExecutable": executableName,
                                    "CFBundleSupportedPlatforms": [platform == 1 ? "MacOSX" : "iPhoneOS"]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: app.appending(path: "Info.plist"))
        try minimalMachO(platform: platform).write(to: app.appending(path: "Fixture"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.appending(path: "Fixture").path)
        return app
    }

    // Deliberately minimal headers for bounds/platform tests; only the end-to-end
    // test invokes clang to produce a real linked iOS executable.
    func minimalMachO(platform: UInt32) -> Data {
        let words: [UInt32] = [0xFEEDFACF, 0x0100000C, 0, 2, 3, 120, 0, 0,
                               0x19, 72, 0x45545F5F, 0x5458, 0, 0,
                               0, 1, 4096, 0, 0, 0, 156, 0, 5, 5, 0, 0,
                               0x32, 24, platform, 0x000E0000, 0x000E0000, 0,
                               0x80000028, 24, 152, 0, 0, 0, 0xD65F03C0]
        var data = Data()
        for word in words {
            for byte in 0..<4 { data.append(UInt8(truncatingIfNeeded: word >> (byte * 8))) }
        }
        return data
    }

    func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: output, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw PortError.command(text) }
        return text
    }
}

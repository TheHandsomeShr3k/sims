import Foundation
import Darwin

/// Bound Foundation's temporary read buffers on long-running worker tasks.
/// Their outer autorelease pool may otherwise live for the entire export.
func forEachFileChunk(_ handle: FileHandle, consume: (Data) throws -> Void) throws {
    while try autoreleasepool(invoking: {
        try Task.checkCancellation()
        guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else { return false }
        try consume(chunk)
        return true
    }) {}
}

/// Map a regular file without Foundation's possible whole-file read fallback.
/// The returned Data owns the mapping and unmaps it when released.
func mapRegularFileReadOnly(_ url: URL) throws -> Data {
    let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) }
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { Darwin.close(fd) }
    var status = stat()
    guard fstat(fd, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    guard status.st_mode & S_IFMT == S_IFREG, status.st_size > 0 else { throw POSIXError(.EINVAL) }
    guard status.st_size <= Int.max else { throw POSIXError(.EFBIG) }
    let length = Int(status.st_size)
    guard let pointer = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0), pointer != MAP_FAILED else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return Data(bytesNoCopy: pointer, count: length, deallocator: .custom { address, count in
        _ = munmap(address, count)
    })
}

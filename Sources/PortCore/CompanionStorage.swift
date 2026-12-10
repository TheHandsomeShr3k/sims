import Foundation

public struct DisposableArtifact: Codable, Sendable, Identifiable {
    public let id: UUID
    public let path: String
    public let kind: String
    public let bytes: Int64
    public let modified: Date
    public let inode: UInt64
}
public struct CleanupReceipt: Sendable {
    public let allocatedBytesRemoved: Int64
    public let freeBytesBefore: Int64
    public let freeBytesAfter: Int64
}
public enum CompanionStorage {
    public static func available(at root: URL) throws -> Int64 {
        let attrs = try FileManager.default.attributesOfFileSystem(forPath: root.path)
        guard let value = attrs[.systemFreeSize] as? NSNumber else { throw PortError.invalid("Freier Speicher nicht ermittelbar.") }
        return value.int64Value
    }
    public static func artifact(_ url: URL, kind: String) throws -> DisposableArtifact {
        try SaveLibrary.safeDirectory(url.deletingLastPathComponent())
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular || attrs[.type] as? FileAttributeType == .typeDirectory else { throw PortError.invalid("Verknüpfungen werden nicht aufgeräumt.") }
        let values = try url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        var bytes = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        if attrs[.type] as? FileAttributeType == .typeDirectory {
            guard let iterator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isSymbolicLinkKey]) else { throw PortError.invalid("Ordner nicht lesbar.") }
            for case let file as URL in iterator {
                let v = try file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isSymbolicLinkKey])
                guard v.isSymbolicLink != true else { throw PortError.invalid("Ordner enthält eine Verknüpfung.") }
                bytes += Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0)
            }
        }
        return DisposableArtifact(id: UUID(), path: url.path, kind: kind, bytes: bytes,
                                  modified: attrs[.modificationDate] as? Date ?? .distantPast,
                                  inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
    }
    public static func remove(_ items: [DisposableArtifact], protected: [URL], volume: URL) throws -> CleanupReceipt {
        let before = try available(at: volume)
        var bytes: Int64 = 0
        for item in items {
            let url = URL(fileURLWithPath: item.path)
            let canonicalPath = url.standardizedFileURL.path
            guard !protected.contains(where: {
                let path = $0.standardizedFileURL.path
                return path == canonicalPath || path.hasPrefix(canonicalPath + "/") || canonicalPath.hasPrefix(path + "/")
            }) else { throw PortError.invalid("Geschützter Ordner: \(url.path)") }
            let fresh = try artifact(url, kind: item.kind)
            guard fresh.inode == item.inode, fresh.modified == item.modified, fresh.bytes == item.bytes else { throw PortError.invalid("Datei inzwischen verändert. Speicherübersicht neu laden.") }
            try FileManager.default.removeItem(at: url); bytes += fresh.bytes
        }
        return CleanupReceipt(allocatedBytesRemoved: bytes, freeBytesBefore: before, freeBytesAfter: try available(at: volume))
    }
}

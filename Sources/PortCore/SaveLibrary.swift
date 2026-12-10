import Foundation
import CryptoKit
import Darwin

public struct SaveRecord: Codable, Equatable, Sendable, Identifiable {
    public let path: String
    public let bytes: Int64
    public let modified: Double
    public let sha256: String
    public var id: String { path }
    public var isSlot: Bool { path.range(of: "^Slot_[0-9a-fA-F]{8}\\.save$", options: .regularExpression) != nil }
}
public struct SaveSnapshot: Codable, Sendable, Identifiable {
    public let id: UUID
    public let date: Date
    public let reason: String
    public let source: String
    public let records: [SaveRecord]
}
public enum SaveLibrary {
    public static func safeDirectory(_ url: URL, create: Bool = false) throws {
        let fm = FileManager.default
        let canonical = url
        guard canonical.isFileURL, canonical.path != "/" else { throw PortError.invalid("Ungültiger Ordner.") }
        // Check every existing component, including the selected root's parents.
        var current = URL(fileURLWithPath: "/")
        for component in canonical.pathComponents.dropFirst() {
            current.appendPathComponent(component)
            if let attrs = try? fm.attributesOfItem(atPath: current.path) {
                guard attrs[.type] as? FileAttributeType == .typeDirectory else { throw PortError.invalid("Verknüpfungen und andere Dateitypen sind hier nicht erlaubt: \(current.path)") }
            } else if create { try fm.createDirectory(at: current, withIntermediateDirectories: false) }
            else { throw PortError.invalid("Ordner fehlt: \(current.path)") }
        }
    }
    public static func inventory(_ root: URL) throws -> [SaveRecord] {
        if !FileManager.default.fileExists(atPath: root.path) { return [] }
        try safeDirectory(root)
        let fm = FileManager.default
        var failure: Error?
        guard let iterator = fm.enumerator(at: root, includingPropertiesForKeys: nil, errorHandler: { _, error in failure = error; return false }) else { throw PortError.invalid("Spielstände nicht lesbar.") }
        var records: [SaveRecord] = []
        for case let file as URL in iterator {
            try Task.checkCancellation()
            let attrs = try fm.attributesOfItem(atPath: file.path)
            if attrs[.type] as? FileAttributeType == .typeDirectory { continue }
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.referenceCount] as? NSNumber)?.intValue == 1 else { throw PortError.invalid("Unsichere Datei im Spielstandordner: \(file.lastPathComponent)") }
            let path = String(file.path.dropFirst(root.path.count + 1))
            guard validPath(path) else { throw PortError.invalid("Ungültiger Spielstandpfad.") }
            let before = try fm.attributesOfItem(atPath: file.path)
            let digest = try hash(file)
            let after = try fm.attributesOfItem(atPath: file.path)
            guard (before[.size] as? NSNumber) == (after[.size] as? NSNumber),
                  (before[.modificationDate] as? Date) == (after[.modificationDate] as? Date),
                  (before[.systemFileNumber] as? NSNumber) == (after[.systemFileNumber] as? NSNumber) else { throw PortError.invalid("Ein Spielstand wurde während der Prüfung verändert. Bitte das Spiel schließen.") }
            records.append(SaveRecord(path: path, bytes: (after[.size] as? NSNumber)?.int64Value ?? 0,
                                      modified: (after[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0, sha256: digest))
        }
        if let failure { throw failure }
        return records.sorted { $0.path < $1.path }
    }
    public static func validPath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.contains("\0") &&
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
    public static func hash(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty { try Task.checkCancellation(); hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public static func sameContent(_ a: [SaveRecord], _ b: [SaveRecord]) -> Bool {
        a.map { "\($0.path):\($0.bytes):\($0.sha256)" }.sorted() == b.map { "\($0.path):\($0.bytes):\($0.sha256)" }.sorted()
    }
    public static func backup(_ source: URL, in store: URL, reason: String) throws -> SaveSnapshot {
        let records = try inventory(source)
        let snapshot = SaveSnapshot(id: UUID(), date: Date(), reason: reason, source: source.path, records: records)
        try safeDirectory(store, create: true)
        let folder = store.appendingPathComponent(snapshot.id.uuidString)
        guard !store.standardizedFileURL.path.hasPrefix(source.standardizedFileURL.path + "/") else { throw PortError.invalid("Die Sicherung darf nicht im Spielstandordner liegen.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            let files = folder.appendingPathComponent("saves")
            try copy(records, from: source, to: files)
            guard sameContent(records, try inventory(files)), sameContent(records, try inventory(source)) else { throw PortError.invalid("Die Sicherung konnte nicht bestätigt werden.") }
            try JSONEncoder().encode(snapshot).write(to: folder.appendingPathComponent("snapshot.json"), options: .atomic)
            return snapshot
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
    }
    public static func snapshots(in store: URL) throws -> [SaveSnapshot] {
        guard FileManager.default.fileExists(atPath: store.path) else { return [] }
        try safeDirectory(store)
        return try FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil).compactMap { folder in
            guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
            try safeDirectory(folder)
            let value = try JSONDecoder().decode(SaveSnapshot.self, from: Data(contentsOf: folder.appendingPathComponent("snapshot.json")))
            guard value.id == id else { throw PortError.invalid("Sicherungskennung stimmt nicht überein.") }
            return value
        }.sorted { $0.date > $1.date }
    }
    public static func copy(_ records: [SaveRecord], from source: URL, to target: URL) throws {
        try safeDirectory(target, create: true)
        for record in records {
            try Task.checkCancellation()
            guard validPath(record.path) else { throw PortError.invalid("Unsicherer Dateipfad.") }
            let from = source.appendingPathComponent(record.path), to = target.appendingPathComponent(record.path)
            try safeDirectory(from.deletingLastPathComponent())
            let attrs = try FileManager.default.attributesOfItem(atPath: from.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular, try hash(from) == record.sha256 else { throw PortError.invalid("Quelldatei verändert: \(record.path)") }
            try safeDirectory(to.deletingLastPathComponent(), create: true)
            if FileManager.default.fileExists(atPath: to.path) { try FileManager.default.removeItem(at: to) }
            try FileManager.default.copyItem(at: from, to: to)
            guard try hash(to) == record.sha256 else { throw PortError.invalid("Kopierprüfung fehlgeschlagen: \(record.path)") }
        }
    }
    /// Full replacement, backed up first. Atomic exchange keeps the old directory
    /// reachable even if the process exits immediately after the commit.
    public static func restore(from source: URL, records: [SaveRecord], to target: URL, backups: URL, expected: [SaveRecord]) throws {
        guard sameContent(expected, try inventory(target)) else { throw PortError.invalid("Spielstände verändert. Bitte Vorschau neu laden.") }
        guard sameContent(records, try inventory(source)) else { throw PortError.invalid("Die ausgewählte Sicherung ist verändert oder unvollständig.") }
        _ = try backup(target, in: backups, reason: "Vor Wiederherstellung / before restore")
        try safeDirectory(target.deletingLastPathComponent(), create: true)
        let stage = target.deletingLastPathComponent().appendingPathComponent(".sims-restore-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stage) }
        try copy(records, from: source, to: stage)
        guard sameContent(records, try inventory(stage)), sameContent(expected, try inventory(target)) else { throw PortError.invalid("Spielstände während der Wiederherstellung verändert.") }
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: target.path) {
            guard renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, target.path, UInt32(RENAME_SWAP)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else { try FileManager.default.moveItem(at: stage, to: target) }
    }
}

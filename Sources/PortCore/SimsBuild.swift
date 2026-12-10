import Foundation
import CryptoKit
import Darwin

public struct SimsBuildReceipt: Sendable {
    public let archiveURL: URL
    public let runtimeVersion: String
    public let gameVersion: String
    public let selectedPackIDs: [String]
    public let contentByteCount: Int64
    public let contentFileCount: Int
    public let contentMode: SimsContentMode
}

public struct SimsAppBuildReceipt: Sendable {
    public let appURL: URL
    public let runtimeVersion: String
    public let gameVersion: String
    public let selectedPackIDs: [String]
    public let contentByteCount: Int64
    public let contentFileCount: Int
    public let contentMode: SimsContentMode
}

private enum SimsOutputKind { case archive, app }

extension PortEngine {
    public func buildSims(plan: SimsBuildPlan, to destination: URL, preferences: CompanionPreferences? = nil,
                          onProgress: @escaping @Sendable (ExportEvent) -> Void) async throws -> SimsBuildReceipt {
        let built = try await buildSimsStaged(plan: plan, to: destination, kind: .archive, preferences: preferences, onProgress: onProgress)
        return SimsBuildReceipt(archiveURL: built.appURL, runtimeVersion: built.runtimeVersion,
                                gameVersion: built.gameVersion, selectedPackIDs: built.selectedPackIDs,
                                contentByteCount: built.contentByteCount, contentFileCount: built.contentFileCount,
                                contentMode: built.contentMode)
    }

    public func buildSimsApp(plan: SimsBuildPlan, to destination: URL, preferences: CompanionPreferences? = nil,
                             onProgress: @escaping @Sendable (ExportEvent) -> Void) async throws -> SimsAppBuildReceipt {
        try await buildSimsStaged(plan: plan, to: destination, kind: .app, preferences: preferences, onProgress: onProgress)
    }

    private func buildSimsStaged(plan: SimsBuildPlan, to destination: URL, kind: SimsOutputKind, preferences: CompanionPreferences?,
                                 onProgress: @escaping @Sendable (ExportEvent) -> Void) async throws -> SimsAppBuildReceipt {
        try Task.checkCancellation()
        onProgress(.init(stage: "Prüfen", message: "Portierungsprofil und ausgewählte Installation erneut prüfen …"))
        let freshProfile = try loadSimsProfile(at: plan.profile.directoryURL)
        guard freshProfile.fingerprint == plan.profile.fingerprint else {
            throw PortError.invalid("Das Portierungsprofil hat sich seit der Auswahl geändert. Bitte erneut prüfen.")
        }
        let fresh: SimsBuildPlan
        if let source = plan.source {
            let freshSource = try inspectSimsSource(macApp: source.macAppURL, packsRoot: source.packsRootURL, profile: freshProfile)
            fresh = try planSimsBuild(source: freshSource, selectedPackIDs: Set(plan.selectedPackIDs),
                                      profile: freshProfile, contentMode: plan.contentMode,
                                      localDisplayName: plan.localDisplayName)
        } else {
            guard plan.contentMode == .filesApp else { throw PortError.invalid("Für eingebettete Inhalte fehlt die Mac-Installation.") }
            fresh = try planSimsRuntime(profile: freshProfile, localDisplayName: plan.localDisplayName)
        }
        guard fresh.localDisplayName == plan.localDisplayName,
              fresh.contentByteCount == plan.contentByteCount, fresh.contentFileCount == plan.contentFileCount,
              fresh.inventoryFingerprint == plan.inventoryFingerprint else {
            throw PortError.invalid("Die Inhaltsauswahl hat sich verändert. Bitte erneut prüfen.")
        }
        guard kind == .app ? destination.pathExtension.lowercased() == "app" :
                ["ipa", "zip"].contains(destination.pathExtension.lowercased()) else {
            throw PortError.invalid(kind == .app ? "Bitte .app als Dateiendung verwenden." : "Bitte .ipa oder .zip als Dateiendung verwenden.")
        }
        let fm = FileManager.default
        let parent = try directory(destination.deletingLastPathComponent())
        let output = parent.appending(path: destination.lastPathComponent)
        for source in [fresh.source?.macAppURL, fresh.source?.packsRootURL, freshProfile.directoryURL].compactMap({ $0 }) {
            guard !isWithin(parent, root: source) else {
                throw PortError.invalid("Das Exportziel darf nicht in der Installation, im Packs-Ordner oder im Portierungsprofil liegen.")
            }
        }
        guard !fm.fileExists(atPath: output.path), !isSymlink(output) else {
            throw PortError.invalid("Die Zieldatei existiert bereits. Bitte einen neuen Namen wählen.")
        }
        let cloneCandidate = try supportsCloning(files: fresh.files, to: parent)
        let required: Int64
        if kind == .app {
            let runtimeAndReserve = try simsBuildSum([freshProfile.runtimeArchiveByteCount,
                                                       freshProfile.metadata.runtimeUncompressedBytes,
                                                       64 * 1_024 * 1_024])
            required = cloneCandidate ? runtimeAndReserve : try simsBuildSum([runtimeAndReserve, fresh.contentByteCount])
        } else {
            required = cloneCandidate ? fresh.minimumFreeBytes : fresh.fullCopyFreeBytes
        }
        try requireFreeSpace(at: parent, bytes: required)
        let stage = parent.appending(path: ".porttoios-\(UUID().uuidString)")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let template = stage.appending(path: "Template.zip")
        let archiveBytes = (try fm.attributesOfItem(atPath: freshProfile.runtimeArchiveURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard archiveBytes > 0 else { throw PortError.invalid("Das Runtime-Archiv ist leer.") }
        onProgress(.init(stage: "Runtime", message: "Geprüfte Runtime \(freshProfile.runtimeVersion) vorbereiten …"))
        let templateHash = try copySimsFile(source: freshProfile.runtimeArchiveURL, destination: template,
                                            expectedBytes: archiveBytes, expectedSHA256: freshProfile.metadata.runtimeArchiveSHA256,
                                            expectedHeader12: nil, expectedHeader96SHA256: nil,
                                            reserveForArchive: required - archiveBytes, progress: { _ in })
        guard templateHash == freshProfile.metadata.runtimeArchiveSHA256.lowercased() else {
            throw PortError.invalid("Die Runtime-Kopie stimmt nicht mit dem freigegebenen Profil überein.")
        }
        let templateNames = try ZIPDirectory.validateAndMarkUTF8(template, markUTF8: false, requireRegularEntries: true)
        let prefix = "Payload/TheSims4.app/"
        guard Set(templateNames).count == templateNames.count,
              templateNames.allSatisfy({ name in
                  (name == "Payload/" || name.hasPrefix(prefix)) && !name.hasPrefix("/") &&
                  !name.contains("\\") && !name.contains("//") && !name.contains("\n") && !name.contains("\r") &&
                  !name.split(separator: "/").contains("..") && !name.split(separator: "/").contains(".")
              }), templateNames.contains(prefix + "Info.plist") else {
            throw PortError.invalid("Das Runtime-Archiv enthält unerwartete Pfade.")
        }
        try await command("/usr/bin/ditto", ["-x", "-k", "--norsrc", "--noextattr", template.path, stage.path])
        try fm.removeItem(at: template)
        let app = stage.appending(path: "Payload/TheSims4.app")
        let inspected = try inspectBundle(app)
        guard inspected.inspection.isDeviceIOS, inspected.inspection.issues.isEmpty,
              inspected.inspection.bundleID == "com.ea.sims4.ipadport",
              inspected.inspection.version == freshProfile.runtimeVersion,
              Int64(inspected.inspection.byteCount) == freshProfile.metadata.runtimeUncompressedBytes else {
            throw PortError.invalid("Die extrahierte Runtime passt nicht zum Portierungsprofil.")
        }
        let gameData = app.appending(path: "GameData")
        guard try simsBuildHash(gameData.appending(path: "SimsPackManifest.json")) == freshProfile.metadata.manifestSHA256.lowercased(),
              try simsBuildHash(gameData.appending(path: "Resources/Default.ini")) == freshProfile.metadata.defaultINIHash.lowercased() else {
            throw PortError.invalid("Runtime und Inhaltsmanifest passen nicht zusammen.")
        }
        let infoURL = app.appending(path: "Info.plist")
        guard var info = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil) as? [String: Any],
              info["PortToIosBundledContent"] as? Bool == true else {
            throw PortError.invalid("Diese Runtime unterstützt den gebündelten Inhaltsmodus noch nicht.")
        }
        guard info["SimsLocalProfileSeed"] as? Bool == true else {
            throw PortError.invalid("Diese Runtime unterstützt den lokalen Spielnamen noch nicht. Bitte ein aktualisiertes Portierungsprofil verwenden.")
        }
        let selected = Set(fresh.selectedPackIDs)
        let includesDiscovered = fresh.source?.packs.contains { selected.contains($0.id) && $0.origin == .discovered } ?? false
        guard !includesDiscovered || info["PortToIosDynamicPacks"] as? Bool == true else {
            throw PortError.invalid("Diese Runtime unterstützt automatisch erkannte Packs noch nicht. Bitte ein aktualisiertes Portierungsprofil verwenden.")
        }
        if let preferences {
            guard info["SimsCompanionSettings"] as? Bool == true else { throw PortError.invalid("Für diese Einstellungen wird Laufzeit 1.38 benötigt.") }
            try preferences.data().write(to: app.appendingPathComponent("BobaSettings.json"), options: .atomic)
        }
        let content = gameData.appending(path: "Content")
        if fm.fileExists(atPath: content.path) {
            guard try enumerate(content).allSatisfy(\.directory) else {
                throw PortError.invalid("Die Runtime-Vorlage enthält bereits Spieldaten. Bitte ein unverändertes Runtime-Profil verwenden.")
            }
            try fm.removeItem(at: content)
        }
        info["PortToIosBundledContent"] = fresh.contentMode == .embedded
        info["SimsLocalDisplayName"] = fresh.localDisplayName
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: infoURL, options: .atomic)
        if let source = fresh.source {
            // A reviewed Mac mode can replace UI.package. Bind the device's
            // base-data check to the exact variant inspected for this export.
            let files = source.baseFiles.map { item in
                let file = item.expected
                return SimsContentFile(path: file.path, bytes: file.bytes,
                                       sha256: file.header12 == nil ? file.sha256 : nil,
                                       header12: file.header12)
            }
            let manifest = SimsBaseDataManifest(schema: 1, baseGameVersion: freshProfile.supportedGameVersion, files: files)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(manifest).write(to: gameData.appending(path: "PortToIosDataManifest.json"), options: .atomic)
        }
        var records: [SimsContentRecord] = []
        if fresh.contentMode == .embedded {
            try fm.createDirectory(at: content, withIntermediateDirectories: false)
            var completed: Int64 = 0
            if fresh.contentByteCount > 0 {
                onProgress(.init(stage: "Datenübernahme", message: "Spieldaten in die Arbeitskopie übernehmen …",
                                 completedBytes: 0, totalBytes: fresh.contentByteCount))
            }
            let rawArchiveBytes = fresh.contentByteCount + freshProfile.metadata.runtimeUncompressedBytes
            let archiveReserve = kind == .app ? 0 : rawArchiveBytes + rawArchiveBytes / 1_000 + 64 * 1_024 * 1_024
            for (index, item) in fresh.files.enumerated() {
                try Task.checkCancellation()
                let target = content.appending(path: item.relativeDestination)
                guard isWithin(target.standardizedFileURL, root: content),
                      !item.relativeDestination.hasPrefix("/"), !item.relativeDestination.split(separator: "/").contains("..") else {
                    throw PortError.invalid("Der Inhaltsplan enthält einen unsicheren Zielpfad.")
                }
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let baseProgress = completed
                let digest = try copySimsFile(source: item.sourceURL, destination: target,
                                              expectedBytes: item.expected.bytes, expectedSHA256: item.expected.sha256,
                                              expectedHeader12: item.expected.header12, expectedHeader96SHA256: item.dbpfHeader96SHA256,
                                              reserveForArchive: archiveReserve) { bytes in
                    let value = ByteCountFormatter.string(fromByteCount: baseProgress + bytes, countStyle: .file)
                    let total = ByteCountFormatter.string(fromByteCount: fresh.contentByteCount, countStyle: .file)
                    onProgress(.init(stage: "Datenübernahme", message: "\(index + 1)/\(fresh.files.count) · \(value) von \(total) · \(item.relativeDestination)",
                                     completedBytes: baseProgress + bytes, totalBytes: fresh.contentByteCount))
                }
                completed += item.expected.bytes
                records.append(.init(path: item.relativeDestination, bytes: item.expected.bytes, sha256: digest))
            }
            let manifest = SimsBuiltContentManifest(schema: 1, baseGameVersion: freshProfile.supportedGameVersion,
                                                    runtimeVersion: freshProfile.runtimeVersion,
                                                    selectedPackIDs: fresh.selectedPackIDs, files: records)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(manifest).write(to: content.appending(path: "PortToIosContentManifest.json"), options: .atomic)
        }
        try Task.checkCancellation()
        let published: URL
        if kind == .app {
            published = try await finalizeStagedIOSAppBundle(stagedApp: app, output: output, onProgress: onProgress)
        } else {
            published = try await finalizeStagedIOSApp(stagedApp: app, stage: stage, output: output, onProgress: onProgress)
        }
        return SimsAppBuildReceipt(appURL: published, runtimeVersion: freshProfile.runtimeVersion,
                                gameVersion: freshProfile.supportedGameVersion, selectedPackIDs: fresh.selectedPackIDs,
                                contentByteCount: fresh.contentByteCount, contentFileCount: fresh.contentFileCount,
                                contentMode: fresh.contentMode)
    }
}

private func simsBuildSum(_ values: [Int64]) throws -> Int64 {
    var sum: Int64 = 0
    for value in values {
        let result = sum.addingReportingOverflow(value)
        guard value >= 0, !result.overflow else { throw PortError.invalid("Der benötigte Speicherplatz ist ungültig.") }
        sum = result.partialValue
    }
    return sum
}

private struct SimsBaseDataManifest: Codable {
    let schema: Int
    let baseGameVersion: String
    let files: [SimsContentFile]
}

private struct SimsContentRecord: Codable {
    let path: String
    let bytes: Int64
    let sha256: String
}

private struct SimsBuiltContentManifest: Codable {
    let schema: Int
    let baseGameVersion: String
    let runtimeVersion: String
    let selectedPackIDs: [String]
    let files: [SimsContentRecord]
}

private func requireFreeSpace(at url: URL, bytes: Int64) throws {
    let free = (try FileManager.default.attributesOfFileSystem(forPath: url.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    guard free >= max(0, bytes) else {
        throw PortError.invalid("Am Exportziel sind \(ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)) freier Speicher erforderlich; verfügbar sind \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)).")
    }
}

private func supportsCloning(files: [SimsCopyItem], to destination: URL) throws -> Bool {
    if files.isEmpty { return true }
    guard (try destination.resourceValues(forKeys: [.volumeSupportsFileCloningKey])).volumeSupportsFileCloning == true else { return false }
    let targetDevice = try FileManager.default.attributesOfFileSystem(forPath: destination.path)[.systemNumber] as? NSNumber
    let roots = Set(files.map { $0.sourceURL.deletingLastPathComponent() })
    for root in roots {
        let sourceDevice = try FileManager.default.attributesOfFileSystem(forPath: root.path)[.systemNumber] as? NSNumber
        if sourceDevice != targetDevice { return false }
    }
    return true
}

/// A clone captures a source file without physically duplicating its blocks.
/// Unsupported filesystems fall back to bounded copying after a fresh capacity
/// check, reserving enough space for the still-to-be-written archive.
private func copySimsFile(source: URL, destination: URL, expectedBytes: Int64, expectedSHA256: String?, expectedHeader12: String?,
                          expectedHeader96SHA256: String?,
                          reserveForArchive: Int64, progress: (Int64) -> Void) throws -> String {
    try Task.checkCancellation()
    let sourceFD = source.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
    guard sourceFD >= 0 else { throw PortError.invalid("Die Quelldatei kann nicht sicher geöffnet werden: \(source.lastPathComponent).") }
    let sourceHandle = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: true)
    defer { try? sourceHandle.close() }
    var before = stat()
    guard fstat(sourceFD, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
          before.st_size == expectedBytes else {
        throw PortError.invalid("Größe oder Dateityp hat sich geändert: \(source.lastPathComponent).")
    }
    let cloned = source.path.withCString { src in
        destination.path.withCString { dst in clonefile(src, dst, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY)) }
    } == 0
    if !cloned {
        let reason = errno
        guard [EXDEV, ENOTSUP, EINVAL, EPERM].contains(reason) else {
            throw PortError.invalid("Die Arbeitskopie von \(source.lastPathComponent) konnte nicht angelegt werden (\(String(cString: strerror(reason)))).")
        }
        try requireFreeSpace(at: destination.deletingLastPathComponent(), bytes: max(0, reserveForArchive) + expectedBytes + 64 * 1_024 * 1_024)
    }
    let writeFD = cloned ? -1 : destination.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, before.st_mode & 0o777) }
    if !cloned && writeFD < 0 { throw PortError.invalid("Die Arbeitskopie konnte nicht sicher erstellt werden.") }
    let writer = cloned ? nil : FileHandle(fileDescriptor: writeFD, closeOnDealloc: true)
    defer { try? writer?.close() }
    var hash = SHA256()
    var consumed: Int64 = 0
    var lastProgress: Int64 = 0
    try forEachFileChunk(sourceHandle) { chunk in
        consumed += Int64(chunk.count)
        guard consumed <= expectedBytes else { throw PortError.invalid("Die Quelle wächst während des Kopierens: \(source.lastPathComponent).") }
        if consumed == Int64(chunk.count), let expectedHeader12 {
            let actualHeader = chunk.prefix(12).map { String(format: "%02x", $0) }.joined()
            guard actualHeader == expectedHeader12 else {
                throw PortError.invalid("Der Paketkopf hat sich seit der Prüfung verändert: \(source.lastPathComponent).")
            }
        }
        if consumed == Int64(chunk.count), let expectedHeader96SHA256 {
            let actual = SHA256.hash(data: chunk.prefix(96)).map { String(format: "%02x", $0) }.joined()
            guard chunk.count >= 96, actual == expectedHeader96SHA256 else {
                throw PortError.invalid("Die Paketstruktur hat sich seit der Prüfung verändert: \(source.lastPathComponent).")
            }
        }
        hash.update(data: chunk)
        try writer?.write(contentsOf: chunk)
        if consumed - lastProgress >= 64 * 1_024 * 1_024 {
            progress(consumed)
            lastProgress = consumed
        }
    }
    try writer?.synchronize()
    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
    var after = stat()
    var pathState = stat()
    let status = source.path.withCString { Darwin.lstat($0, &pathState) }
    guard consumed == expectedBytes, fstat(sourceFD, &after) == 0, status == 0,
          before.st_ino == after.st_ino, before.st_dev == after.st_dev,
          before.st_size == after.st_size,
          before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
          before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
          before.st_ino == pathState.st_ino, before.st_dev == pathState.st_dev,
          pathState.st_mode & S_IFMT == S_IFREG else {
        throw PortError.invalid("Die Quelle wurde während des Kopierens verändert: \(source.lastPathComponent).")
    }
    if let expectedSHA256, digest != expectedSHA256.lowercased() {
        throw PortError.invalid("Die Dateiprüfsumme stimmt nicht mit dem Profil überein: \(source.lastPathComponent).")
    }
    guard try simsBuildHash(destination) == digest else {
        throw PortError.invalid("Die Arbeitskopie stimmt nicht mit der Quelle überein: \(source.lastPathComponent).")
    }
    progress(consumed)
    return digest
}

private func simsBuildHash(_ url: URL) throws -> String {
    let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
    guard descriptor >= 0 else { throw PortError.invalid("Die Datei kann nicht sicher geprüft werden: \(url.lastPathComponent).") }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
        throw PortError.invalid("Die geprüfte Datei ist keine reguläre Datei.")
    }
    var hash = SHA256()
    try forEachFileChunk(handle) { data in
        hash.update(data: data)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

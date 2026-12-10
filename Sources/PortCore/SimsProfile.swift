import Foundation
import CryptoKit
import Darwin

public enum SimsContentMode: String, CaseIterable, Sendable {
    case embedded
    case filesApp
}

public enum SimsLocalDisplayName {
    public static let defaultValue = "Spieler"

    public static func normalized(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard (1...40).contains(value.unicodeScalars.count), value.utf8.count <= 160,
              !value.unicodeScalars.contains(where: {
                  switch $0.properties.generalCategory {
                  case .control, .format, .surrogate: true
                  default: false
                  }
              }) else {
            throw PortError.invalid("Der lokale Spielname muss 1–40 Unicode-Zeichen und höchstens 160 UTF-8-Bytes enthalten; Steuer- und Formatzeichen sind nicht erlaubt.")
        }
        return value
    }
}

public enum SimsPackOrigin: String, Sendable {
    case pinned
    case discovered
    case unsupported
}

public struct SimsProfile: Sendable {
    public let runtimeVersion: String
    public let supportedGameVersion: String
    let directoryURL: URL
    let metadata: SimsProfileMetadata
    let packManifest: SimsPackManifest
    let fingerprint: String
    let runtimeArchiveByteCount: Int64
    var runtimeArchiveURL: URL { directoryURL.appending(path: "runtime.zip") }
}

public struct SimsSourceInspection: Sendable {
    public let macAppURL: URL
    public let packsRootURL: URL?
    public let gameVersion: String
    public let baseByteCount: Int64
    public let baseFileCount: Int
    public let packs: [SimsPackInspection]
    public let issues: [String]
    public let compatible: Bool
    let profileFingerprint: String
    let inventoryFingerprint: String
    let baseFiles: [SimsCopyItem]
    let packFiles: [String: [SimsCopyItem]]
    let packFingerprints: [String: String]
}

public struct SimsPackInspection: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let fullByteCount: Int64
    public let deltaByteCount: Int64
    public let valid: Bool
    public let hasDelta: Bool
    public let issues: [String]
    public let origin: SimsPackOrigin
}

public struct SimsBuildPlan: Sendable {
    public let localDisplayName: String
    public let contentByteCount: Int64
    public let contentFileCount: Int
    public let minimumFreeBytes: Int64
    public let fullCopyFreeBytes: Int64
    public let selectedPackIDs: [String]
    public let contentMode: SimsContentMode
    let profile: SimsProfile
    let source: SimsSourceInspection?
    let files: [SimsCopyItem]
    let inventoryFingerprint: String
}

struct SimsCopyItem: Sendable {
    let sourceURL: URL
    let relativeDestination: String
    let expected: SimsContentFile
    let dbpfHeader96SHA256: String?

    init(sourceURL: URL, relativeDestination: String, expected: SimsContentFile, dbpfHeader96SHA256: String? = nil) {
        self.sourceURL = sourceURL
        self.relativeDestination = relativeDestination
        self.expected = expected
        self.dbpfHeader96SHA256 = dbpfHeader96SHA256
    }
}

struct SimsContentFile: Codable, Sendable, Equatable {
    let path: String
    let bytes: Int64
    let sha256: String?
    let header12: String?
}

struct SimsProfileMetadata: Codable, Sendable {
    let schema: Int
    let supportedGameVersion: String
    let runtimeVersion: String
    let defaultINIHash: String
    let macExecutableSHA256: [String]
    let runtimeArchiveSHA256: String
    let manifestSHA256: String
    let runtimeUncompressedBytes: Int64
    let baseDataFiles: [SimsContentFile]
    let baseDataFileVariants: [SimsContentFile]?
    let nativePackIDs: [String: Int]?
}

struct SimsPackManifest: Codable, Sendable {
    let schema_version: Int
    let content_only: Bool
    let base_game_version: String
    let base_default_ini_sha256: String
    let packs: [SimsManifestPack]
}

struct SimsManifestPack: Codable, Sendable {
    let id: String
    let `enum`: Int
    let full: SimsManifestTree?
    let delta: SimsManifestTree?
}

struct SimsManifestTree: Codable, Sendable {
    let version: [String: String]
    let files: [SimsContentFile]
}

extension PortEngine {
    public func loadSimsProfile(at resources: URL) throws -> SimsProfile {
        let root = try simsDirectory(resources)
        let profileURL = root.appending(path: "profile.json")
        let profileData = try simsReadSmallRegular(profileURL, limit: 8 * 1_024 * 1_024)
        let metadata = try JSONDecoder().decode(SimsProfileMetadata.self, from: profileData)
        guard metadata.schema == 1, !metadata.supportedGameVersion.isEmpty,
              !metadata.runtimeVersion.isEmpty, metadata.runtimeUncompressedBytes > 0,
              simsSHAString(metadata.defaultINIHash), simsSHAString(metadata.runtimeArchiveSHA256),
              simsSHAString(metadata.manifestSHA256), !metadata.macExecutableSHA256.isEmpty,
              metadata.macExecutableSHA256.allSatisfy(simsSHAString) else {
            throw PortError.invalid("Das Portierungsprofil ist unvollständig oder verwendet ein unbekanntes Format.")
        }
        try simsValidateFileList(metadata.baseDataFiles)
        guard !metadata.baseDataFiles.isEmpty else { throw PortError.invalid("Dem Profil fehlt das Grundspiel-Inventar.") }
        if let variants = metadata.baseDataFileVariants {
            let base = Dictionary(uniqueKeysWithValues: metadata.baseDataFiles.map { ($0.path, $0) })
            guard !variants.isEmpty, variants.count <= 64 else {
                throw PortError.invalid("Das Profil enthält eine ungültige Liste von Inhaltsvarianten.")
            }
            for variant in variants {
                try simsValidateFileList([variant])
                guard let original = base[variant.path], variant.sha256 != nil,
                      (variant.header12 != nil) == (original.header12 != nil) else {
                    throw PortError.invalid("Eine Inhaltsvariante ist nicht durch einen vollständigen Prüfwert abgesichert.")
                }
            }
            for group in Dictionary(grouping: variants, by: \.path).values {
                guard (2...4).contains(group.count), Set(group.compactMap(\.sha256)).count == group.count else {
                    throw PortError.invalid("Die Inhaltsvarianten sind unvollständig oder doppelt.")
                }
            }
        }
        let manifestData = try simsReadSmallRegular(root.appending(path: "SimsPackManifest.json"), limit: 4 * 1_024 * 1_024)
        guard simsDigest(manifestData) == metadata.manifestSHA256 else {
            throw PortError.invalid("Das Pack-Inventar passt nicht zum Portierungsprofil.")
        }
        try simsValidateManifestShape(manifestData)
        let manifest = try JSONDecoder().decode(SimsPackManifest.self, from: manifestData)
        guard manifest.schema_version == 1, manifest.content_only,
              manifest.base_game_version == metadata.supportedGameVersion,
              manifest.base_default_ini_sha256 == metadata.defaultINIHash,
              manifest.packs.count <= 160,
              Set(manifest.packs.map(\.id)).count == manifest.packs.count,
              Set(manifest.packs.map(\.enum)).count == manifest.packs.count else {
            throw PortError.invalid("Grundspielversion und Pack-Inventar stimmen nicht überein.")
        }
        for pack in manifest.packs {
            guard simsPackID(pack.id), pack.enum > 0, pack.full != nil || pack.delta != nil else {
                throw PortError.invalid("Das Pack-Inventar enthält einen ungültigen Eintrag.")
            }
            if let full = pack.full { try simsValidateTreeShape(full, delta: false) }
            if let delta = pack.delta { try simsValidateTreeShape(delta, delta: true) }
        }
        if let native = metadata.nativePackIDs {
            guard !native.isEmpty, native.count <= 149,
                  native.keys.allSatisfy(simsPackID),
                  native.values.allSatisfy({ (1...149).contains($0) }),
                  Set(native.values).count == native.count,
                  manifest.packs.allSatisfy({ native[$0.id] == $0.enum }) else {
                throw PortError.invalid("Die native Pack-Zuordnung passt nicht zum geprüften Inventar.")
            }
        }
        guard try simsHashFile(root.appending(path: "runtime.zip")) == metadata.runtimeArchiveSHA256 else {
            throw PortError.invalid("Die Laufzeitdatei stimmt nicht mit dem geprüften Profil überein.")
        }
        return SimsProfile(runtimeVersion: metadata.runtimeVersion,
                           supportedGameVersion: metadata.supportedGameVersion,
                           directoryURL: root, metadata: metadata, packManifest: manifest,
                           fingerprint: simsDigest(profileData),
                           runtimeArchiveByteCount: try simsRegularSize(root.appending(path: "runtime.zip")))
    }

    public func inspectSimsSource(macApp: URL, packsRoot: URL?, profile: SimsProfile) throws -> SimsSourceInspection {
        try Task.checkCancellation()
        let app = try simsDirectory(macApp)
        guard app.pathExtension.lowercased() == "app" else { throw PortError.invalid("Bitte die installierte Mac-App von Die Sims 4 auswählen.") }
        let contents = try simsDirectory(app.appending(path: "Contents"))
        let resources = try simsDirectory(contents.appending(path: "Resources"))
        let defaultData = try simsReadSmallRegular(resources.appending(path: "Default.ini"), limit: 16_384)
        let version = try simsParseVersion(defaultData)
        guard let gameVersion = version["gameversion"], gameVersion == profile.supportedGameVersion,
              simsDigest(defaultData) == profile.metadata.defaultINIHash else {
            throw PortError.invalid("Diese Installation passt nicht zum Profil. Unterstützt wird Die Sims 4 \(profile.supportedGameVersion).")
        }
        let plistData = try simsReadSmallRegular(contents.appending(path: "Info.plist"), limit: 1_048_576)
        guard let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let executable = plist["CFBundleExecutable"] as? String,
              simsSafePath(executable), !executable.contains("/") else {
            throw PortError.invalid("Die Mac-App enthält keinen sicheren Namen für die Programmdatei.")
        }
        let macOS = try simsDirectory(contents.appending(path: "MacOS"))
        let executableHash = try simsHashFile(macOS.appending(path: executable))
        guard profile.metadata.macExecutableSHA256.contains(executableHash) else {
            throw PortError.invalid("Die Programmdatei wurde nicht für dieses Portierungsprofil geprüft. Bitte die passende Installation verwenden.")
        }
        let dataRoot = try simsDirectory(contents.appending(path: "Data"))
        let variants = Dictionary(grouping: profile.metadata.baseDataFileVariants ?? [], by: \.path)
        let baseInventory = try profile.metadata.baseDataFiles.map { original in
            guard let choices = variants[original.path] else { return original }
            let digest = try simsHashFile(dataRoot.appending(path: original.path))
            guard let selected = choices.first(where: { $0.sha256 == digest }) else {
                throw PortError.invalid("\(original.path) entspricht keiner geprüften Original- oder Modusvariante.")
            }
            return selected
        }
        let baseFiles = try simsValidateInventory(root: dataRoot, expected: baseInventory,
                                                 destinationPrefix: "Data")
        let baseBytes = try simsSum(baseFiles.map(\.expected.bytes))
        let fm = FileManager.default
        let foundPacks: URL?
        if let packsRoot {
            foundPacks = try simsDirectory(packsRoot)
        } else {
            let candidate = app.deletingLastPathComponent().appending(path: "The Sims 4 Packs")
            foundPacks = fm.fileExists(atPath: candidate.path) ? try simsDirectory(candidate) : nil
        }
        let deltaPath = contents.appending(path: "Delta")
        let deltaRoot = fm.fileExists(atPath: deltaPath.path) ? try simsDirectory(deltaPath) : nil
        var packs: [SimsPackInspection] = []
        var filesByPack: [String: [SimsCopyItem]] = [:]
        var packFingerprints: [String: String] = [:]
        let pinned = Dictionary(uniqueKeysWithValues: profile.packManifest.packs.map { ($0.id, $0) })
        var candidates = Set(profile.packManifest.packs.filter { $0.full != nil }.map(\.id))
        candidates.formUnion(try simsPackCandidates(at: foundPacks))
        // Existing Delta-only reference entries are benign until a full folder
        // appears. Unrecognized orphan Delta folders still deserve an error row.
        candidates.formUnion(try simsPackCandidates(at: deltaRoot).filter { pinned[$0]?.full != nil || pinned[$0] == nil })
        for id in candidates.sorted() {
            try Task.checkCancellation()
            let pack = pinned[id]
            let nativeEnum = profile.metadata.nativePackIDs?[id]
            let origin: SimsPackOrigin = pack?.full != nil ? .pinned : (nativeEnum != nil ? .discovered : .unsupported)
            var problems: [String] = []
            var validated: [SimsCopyItem] = []
            var deltaValid = false
            var fullBytes = try simsSum(pack?.full?.files.map(\.bytes) ?? [])
            var deltaBytes = try simsSum(pack?.delta?.files.map(\.bytes) ?? [])
            do {
                guard origin != .unsupported else {
                    throw PortError.invalid("\(id) ist in der geprüften nativen Pack-Zuordnung nicht enthalten. Ein aktualisiertes Portierungsprofil ist erforderlich.")
                }
                guard let foundPacks else { throw PortError.invalid("Kein Pack-Ordner ausgewählt oder gefunden.") }
                let fullRoot = try simsDirectory(foundPacks.appending(path: id))
                let full: SimsManifestTree
                if let expectedFull = pack?.full {
                    full = expectedFull
                    validated += try simsValidateInventory(root: fullRoot, expected: full.files,
                        destinationPrefix: "The Sims 4 Packs/\(id)", entryLimit: 512)
                    try simsValidateVersionFile(fullRoot, expected: full.version)
                } else {
                    let discovered = try simsDiscoverTree(root: fullRoot, delta: false, destinationPrefix: "The Sims 4 Packs/\(id)")
                    full = discovered.tree
                    validated += discovered.files
                    fullBytes = try simsSum(full.files.map(\.bytes))
                }
                var acceptedDelta: SimsManifestTree?
                if origin == .pinned, let delta = pack?.delta {
                    guard let deltaRoot else { throw PortError.invalid("Der passende Delta-Ordner fehlt.") }
                    let selectedDelta = try simsDirectory(deltaRoot.appending(path: id))
                    let deltaFiles = try simsValidateInventory(root: selectedDelta, expected: delta.files,
                                                               destinationPrefix: "Delta/\(id)", entryLimit: 512)
                    try simsValidateVersionFile(selectedDelta, expected: delta.version)
                    validated += deltaFiles
                    acceptedDelta = delta
                } else if origin == .discovered {
                    guard let deltaRoot else { throw PortError.invalid("Der passende Delta-Ordner fehlt.") }
                    let discovered = try simsDiscoverTree(root: deltaRoot.appending(path: id), delta: true, destinationPrefix: "Delta/\(id)")
                    acceptedDelta = discovered.tree
                    validated += discovered.files
                    deltaBytes = try simsSum(discovered.tree.files.map(\.bytes))
                }
                if let delta = acceptedDelta {
                    guard delta.version["packversion"] == gameVersion else {
                        let actual = delta.version["packversion"] ?? "unbekannt"
                        throw PortError.invalid("Die Delta-Version \(actual) passt nicht zur unterstützten Spielversion \(gameVersion). Ein aktualisiertes Portierungsprofil ist erforderlich.")
                    }
                    if origin == .discovered {
                        guard simsAssetVersion(full.version["assetsversion"], matches: id),
                              simsAssetVersion(delta.version["assetsversion"], matches: id),
                              simsAssetVersion(delta.version["baseassetsversion"], matches: id) else {
                            throw PortError.invalid("Die Inhaltsversionen gehören nicht zum Pack-Ordner \(id). Bitte das passende vollständige Pack mit seinem Delta-Ordner verwenden.")
                        }
                    }
                    guard full.version["assetsversion"] == delta.version["baseassetsversion"] else {
                        throw PortError.invalid("Pack- und Delta-Inhaltsversion passen nicht zusammen.")
                    }
                    deltaValid = true
                }
                guard let packEnum = pack?.enum ?? nativeEnum else { throw PortError.invalid("Die native Pack-Zuordnung fehlt.") }
                let measured = SimsManifestPack(id: id, enum: packEnum, full: full, delta: acceptedDelta)
                packFingerprints[id] = try simsFingerprint(SimsPackFingerprint(origin: origin.rawValue, pack: measured))
                filesByPack[id] = validated
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                problems.append(error.localizedDescription)
            }
            packs.append(SimsPackInspection(id: id, name: id, fullByteCount: fullBytes, deltaByteCount: deltaBytes,
                valid: problems.isEmpty, hasDelta: deltaValid, issues: problems, origin: origin))
        }
        let fingerprint = try simsInventoryFingerprint(profile: profile, mode: .embedded,
            files: baseFiles + filesByPack.keys.sorted().flatMap { filesByPack[$0] ?? [] }, packFingerprints: packFingerprints)
        return SimsSourceInspection(macAppURL: app, packsRootURL: foundPacks,
            gameVersion: gameVersion, baseByteCount: baseBytes, baseFileCount: baseFiles.count,
            packs: packs, issues: [], compatible: true,
            profileFingerprint: profile.fingerprint, inventoryFingerprint: fingerprint,
            baseFiles: baseFiles, packFiles: filesByPack, packFingerprints: packFingerprints)
    }

    public func planSimsBuild(source: SimsSourceInspection, selectedPackIDs: Set<String>,
                              profile: SimsProfile, contentMode: SimsContentMode = .embedded,
                              localDisplayName: String = SimsLocalDisplayName.defaultValue) throws -> SimsBuildPlan {
        if contentMode == .filesApp { return try planSimsRuntime(profile: profile, localDisplayName: localDisplayName) }
        guard source.compatible, source.issues.isEmpty, source.profileFingerprint == profile.fingerprint,
              source.gameVersion == profile.supportedGameVersion else {
            throw PortError.invalid("Die Installation muss mit diesem Profil erneut geprüft werden.")
        }
        let selected = selectedPackIDs.sorted()
        let byID = Dictionary(uniqueKeysWithValues: source.packs.map { ($0.id, $0) })
        for id in selected {
            guard let pack = byID[id], pack.valid, source.packFiles[id] != nil else {
                throw PortError.invalid("\(id) ist nicht vollständig geprüft und kann nicht übernommen werden.")
            }
        }
        let files = source.baseFiles + selected.flatMap { source.packFiles[$0] ?? [] }
        return try simsMakePlan(profile: profile, source: source, selected: selected, files: files, mode: .embedded,
                               localDisplayName: localDisplayName)
    }

    public func planSimsRuntime(profile: SimsProfile,
                                localDisplayName: String = SimsLocalDisplayName.defaultValue) throws -> SimsBuildPlan {
        try simsMakePlan(profile: profile, source: nil, selected: [], files: [], mode: .filesApp,
                         localDisplayName: localDisplayName)
    }
}

private func simsMakePlan(profile: SimsProfile, source: SimsSourceInspection?, selected: [String],
                          files: [SimsCopyItem], mode: SimsContentMode, localDisplayName: String) throws -> SimsBuildPlan {
    let name = try SimsLocalDisplayName.normalized(localDisplayName)
    guard Set(files.map(\.relativeDestination)).count == files.count else {
        throw PortError.invalid("Der Bauplan enthält doppelte Zielpfade.")
    }
    let bytes = try simsSum(files.map(\.expected.bytes))
    let combined = try simsSum([bytes, profile.metadata.runtimeUncompressedBytes])
    let overhead = (try simsSum([combined, 999])) / 1_000
    let archiveBound = try simsSum([combined, overhead, 64 * 1_024 * 1_024])
    let minimum = try simsSum([archiveBound, profile.metadata.runtimeUncompressedBytes,
                              profile.runtimeArchiveByteCount, 64 * 1_024 * 1_024])
    return SimsBuildPlan(localDisplayName: name, contentByteCount: bytes, contentFileCount: files.count,
        minimumFreeBytes: minimum, fullCopyFreeBytes: try simsSum([minimum, bytes]),
        selectedPackIDs: selected, contentMode: mode, profile: profile, source: source, files: files,
        inventoryFingerprint: try simsInventoryFingerprint(profile: profile, mode: mode, files: files,
            packFingerprints: Dictionary(uniqueKeysWithValues: selected.map { ($0, source?.packFingerprints[$0] ?? "") })))
}

private func simsSafePath(_ path: String) -> Bool {
    guard !path.isEmpty, path.utf8.count < 1_024, !path.hasPrefix("/"), !path.hasSuffix("/"),
          !path.contains("\\"), !path.contains("\0"), !path.contains("\n"), !path.contains("\r") else { return false }
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    return parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
}

private func simsPackID(_ id: String) -> Bool {
    id.range(of: "^(EP|GP|SP|FP)[0-9]{2,3}$", options: .regularExpression) != nil
}

private func simsAssetVersion(_ value: String?, matches id: String) -> Bool {
    guard let value, value.utf8.count < 128 else { return false }
    let escapedID = NSRegularExpression.escapedPattern(for: id.lowercased())
    return value.range(of: "^1\\.assets\\.[A-Za-z0-9_-]{1,64}-" + escapedID + "\\.[0-9]+$", options: .regularExpression) != nil
}

private func simsSHAString(_ value: String) -> Bool {
    value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

private func simsDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func simsDirectory(_ url: URL) throws -> URL {
    guard url.isFileURL else { throw PortError.invalid("Bitte einen lokalen Ordner auswählen.") }
    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink != true else {
        throw PortError.invalid("\(url.lastPathComponent) muss ein regulärer Ordner sein.")
    }
    return url.standardizedFileURL.resolvingSymlinksInPath()
}

private func simsRegularSize(_ url: URL) throws -> Int64 {
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize, size >= 0 else {
        throw PortError.invalid("\(url.lastPathComponent) muss eine reguläre Datei sein.")
    }
    return Int64(size)
}

private func simsReadSmallRegular(_ url: URL, limit: Int) throws -> Data {
    let (handle, before) = try simsOpenRegular(url)
    defer { try? handle.close() }
    let size = before.st_size
    guard size > 0, size <= limit else { throw PortError.invalid("\(url.lastPathComponent) ist leer oder ungewöhnlich groß.") }
    var data = Data()
    while let chunk = try handle.read(upToCount: min(65_536, Int(size) - data.count + 1)), !chunk.isEmpty {
        try Task.checkCancellation()
        data.append(chunk)
        guard data.count <= size else { throw PortError.invalid("\(url.lastPathComponent) hat sich während des Lesens geändert.") }
    }
    guard data.count == size else { throw PortError.invalid("\(url.lastPathComponent) hat sich während des Lesens geändert.") }
    try simsCheckSnapshot(url, handle: handle, before: before)
    return data
}

private func simsHashFile(_ url: URL) throws -> String {
    let (handle, before) = try simsOpenRegular(url)
    defer { try? handle.close() }
    var hash = SHA256()
    var count: Int64 = 0
    try forEachFileChunk(handle) { chunk in
        hash.update(data: chunk)
        count = try simsSum([count, Int64(chunk.count)])
        guard count <= before.st_size else { throw PortError.invalid("\(url.lastPathComponent) hat sich während der Prüfung geändert.") }
    }
    guard count == before.st_size else {
        throw PortError.invalid("\(url.lastPathComponent) hat sich während der Prüfung geändert.")
    }
    try simsCheckSnapshot(url, handle: handle, before: before)
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

private func simsOpenRegular(_ url: URL) throws -> (FileHandle, stat) {
    let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
    guard descriptor >= 0 else { throw PortError.invalid("\(url.lastPathComponent) lässt sich nicht sicher öffnen.") }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
        Darwin.close(descriptor)
        throw PortError.invalid("\(url.lastPathComponent) muss eine reguläre Datei sein.")
    }
    return (FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), info)
}

private func simsCheckSnapshot(_ url: URL, handle: FileHandle, before: stat) throws {
    var after = stat()
    var pathState = stat()
    let status = url.path.withCString { Darwin.lstat($0, &pathState) }
    guard fstat(handle.fileDescriptor, &after) == 0, status == 0,
          before.st_ino == after.st_ino, before.st_dev == after.st_dev,
          before.st_size == after.st_size,
          before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
          before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
          before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
          before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
          before.st_ino == pathState.st_ino, before.st_dev == pathState.st_dev,
          pathState.st_mode & S_IFMT == S_IFREG else {
        throw PortError.invalid("\(url.lastPathComponent) hat sich während der Prüfung geändert.")
    }
}

private func simsValidateFileList(_ files: [SimsContentFile]) throws {
    guard !files.isEmpty, files.count <= 50_000, Set(files.map(\.path)).count == files.count else {
        throw PortError.invalid("Das Inhaltsinventar ist leer, zu groß oder enthält doppelte Pfade.")
    }
    for file in files {
        guard simsSafePath(file.path), file.bytes >= 0, file.sha256 != nil || file.header12 != nil else {
            throw PortError.invalid("Das Inhaltsinventar enthält einen ungültigen Dateieintrag.")
        }
        if let sha = file.sha256, !simsSHAString(sha) { throw PortError.invalid("Ungültiger SHA-256-Wert im Inhaltsinventar.") }
        if let header = file.header12 {
            guard file.bytes >= 12, header.count == 24, header.hasPrefix("44425046"),
                  header.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw PortError.invalid("Ungültiger Paketkopf im Inhaltsinventar.")
            }
        }
    }
}

private func simsValidateTreeShape(_ tree: SimsManifestTree, delta: Bool) throws {
    try simsValidateFileList(tree.files)
    guard tree.files.count <= 256, tree.files.allSatisfy({ file in
        let components = file.path.split(separator: "/")
        guard file.bytes > 0, components.count <= 8,
              components.allSatisfy({ $0.utf8.count <= 255 }),
              file.path.utf8.allSatisfy({ (32...126).contains($0) && $0 != 58 && $0 != 37 }) else { return false }
        if file.path.hasSuffix(".package") || file.path.hasSuffix(".world") {
            return file.header12 != nil && file.sha256 == nil
        }
        return (file.path.hasSuffix(".cfg") || file.path.hasSuffix(".ini")) && file.bytes <= 16_384 && file.sha256 != nil && file.header12 == nil
    }) else { throw PortError.invalid("Das Pack-Inventar überschreitet die Grenzen der Laufzeitprüfung.") }
    let keys = delta ? ["packversion", "assetsversion", "baseassetsversion"] : ["packversion", "assetsversion"]
    guard Set(tree.version.keys) == Set(keys), tree.version.values.allSatisfy({ !$0.isEmpty && $0.utf8.count < 128 }) else {
        throw PortError.invalid("Ein Pack enthält ungültige Versionsmetadaten.")
    }
    let required = delta ? ["Version.ini", "ResourceClient.cfg", "ResourceSimulation.cfg", "ClientDeltaBuild0.package", "SimulationDeltaBuild0.package"]
        : ["Version.ini", "ResourceClient.cfg", "ResourceSimulation.cfg", "ClientFullBuild0.package", "SimulationFullBuild0.package"]
    guard Set(required).isSubset(of: Set(tree.files.map(\.path))) else {
        throw PortError.invalid("Ein Pack-Inventar enthält nicht alle Pflichtdateien.")
    }
}

private struct SimsPackFingerprint: Encodable {
    let origin: String
    let pack: SimsManifestPack
}

private struct SimsInventoryFingerprint: Encodable {
    let profile: String
    let mode: String
    let files: [SimsFingerprintFile]
    let packs: [String: String]
}

private struct SimsFingerprintFile: Encodable {
    let destination: String
    let expected: SimsContentFile
    let dbpfHeader96SHA256: String?
}

private func simsFingerprint<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return simsDigest(try encoder.encode(value))
}

private func simsInventoryFingerprint(profile: SimsProfile, mode: SimsContentMode,
                                      files: [SimsCopyItem], packFingerprints: [String: String]) throws -> String {
    let records = files.sorted { $0.relativeDestination < $1.relativeDestination }.map {
        SimsFingerprintFile(destination: $0.relativeDestination, expected: $0.expected, dbpfHeader96SHA256: $0.dbpfHeader96SHA256)
    }
    return try simsFingerprint(SimsInventoryFingerprint(profile: profile.fingerprint, mode: mode.rawValue,
        files: records, packs: packFingerprints))
}

private func simsPackCandidates(at root: URL?) throws -> Set<String> {
    guard let root else { return [] }
    let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [], options: [])
    guard children.count <= 4_096 else { throw PortError.invalid("Der Pack-Ordner enthält ungewöhnlich viele Einträge.") }
    return Set(children.map(\.lastPathComponent).filter(simsPackID))
}

private func simsDynamicRelative(_ path: String) -> Bool {
    let parts = path.split(separator: "/")
    return simsSafePath(path) && parts.count <= 8 && parts.allSatisfy { $0.utf8.count <= 255 }
        && path.utf8.allSatisfy { (32...126).contains($0) && $0 != 58 && $0 != 37 }
}

/// Creates a bounded inventory only for pack IDs known by this exact runtime.
/// Large package contents stay on disk; their structure is checked from 96 bytes.
private func simsDiscoverTree(root: URL, delta: Bool, destinationPrefix: String) throws -> (tree: SimsManifestTree, files: [SimsCopyItem]) {
    let root = try simsDirectory(root)
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
    var enumerationError: (any Error)?
    guard let iterator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, error in
        enumerationError = error
        return false
    }) else { throw PortError.invalid("Der zusätzliche Pack-Ordner lässt sich nicht lesen.") }
    var records: [SimsContentFile] = []
    var packageHeaders: [String: String] = [:]
    var versionData: Data?
    var examined = 0
    for case let enumerated as URL in iterator {
        try Task.checkCancellation()
        examined += 1
        guard examined <= 512 else { throw PortError.invalid("Ein zusätzlicher Pack-Ordner enthält zu viele Einträge.") }
        let file = enumerated.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            .appending(path: enumerated.lastPathComponent)
        guard file.path.hasPrefix(root.path + "/") else { throw PortError.invalid("Ein Pack-Pfad verlässt den ausgewählten Ordner.") }
        let relative = String(file.path.dropFirst(root.path.count + 1))
        let values = try file.resourceValues(forKeys: keys)
        guard values.isSymbolicLink != true else { throw PortError.invalid("\(relative) ist eine nicht unterstützte Verknüpfung.") }
        if values.isRegularFile == true, file.lastPathComponent == ".DS_Store" || file.lastPathComponent.hasPrefix("._") { continue }
        guard simsDynamicRelative(relative) else { throw PortError.invalid("Der zusätzliche Pack enthält einen unsicheren Pfad: \(relative).") }
        if values.isDirectory == true { continue }
        guard values.isRegularFile == true, records.count < 256, let byteCount = values.fileSize, byteCount > 0 else {
            throw PortError.invalid("Der zusätzliche Pack enthält eine leere, besondere oder nicht unterstützte Datei: \(relative).")
        }
        let size = Int64(byteCount)
        if relative.hasSuffix(".package") || relative.hasSuffix(".world") {
            let header = try simsDBPFHeader(file, expectedBytes: size)
            packageHeaders[relative] = simsDigest(header)
            records.append(SimsContentFile(path: relative, bytes: size, sha256: nil,
                header12: header.prefix(12).map { String(format: "%02x", $0) }.joined()))
        } else if relative.hasSuffix(".cfg") || relative.hasSuffix(".ini") {
            let data = try simsReadSmallRegular(file, limit: 16_384)
            guard data.count == size else { throw PortError.invalid("\(relative) hat sich während der Prüfung geändert.") }
            if relative == "Version.ini" { versionData = data }
            records.append(SimsContentFile(path: relative, bytes: size, sha256: simsDigest(data), header12: nil))
        } else { throw PortError.invalid("Der zusätzliche Pack enthält eine nicht unterstützte Datei: \(relative).") }
    }
    if let enumerationError { throw enumerationError }
    guard let versionData else { throw PortError.invalid("Dem zusätzlichen Pack fehlt Version.ini.") }
    let parsed = try simsParseVersion(versionData)
    let versionKeys = delta ? ["packversion", "assetsversion", "baseassetsversion"] : ["packversion", "assetsversion"]
    guard versionKeys.allSatisfy({ parsed[$0] != nil }) else { throw PortError.invalid("Die Pack-Versionsdatei ist unvollständig.") }
    let version = Dictionary(uniqueKeysWithValues: versionKeys.map { ($0, parsed[$0]!) })
    let tree = SimsManifestTree(version: version, files: records.sorted { $0.path < $1.path })
    try simsValidateTreeShape(tree, delta: delta)
    let checked = try simsValidateInventory(root: root, expected: tree.files, destinationPrefix: destinationPrefix, entryLimit: 512)
    let files = checked.map {
        SimsCopyItem(sourceURL: $0.sourceURL, relativeDestination: $0.relativeDestination, expected: $0.expected,
                     dbpfHeader96SHA256: packageHeaders[$0.expected.path])
    }
    return (tree, files)
}

private func simsDBPFHeader(_ url: URL, expectedBytes: Int64) throws -> Data {
    let invalid = PortError.invalid("\(url.lastPathComponent) enthält keine unterstützte DBPF-Paketstruktur.")
    let (handle, before) = try simsOpenRegular(url)
    defer { try? handle.close() }
    guard before.st_size == expectedBytes, expectedBytes >= 96 else { throw invalid }
    let bytes = try handle.read(upToCount: 96) ?? Data()
    guard bytes.count == 96 else { throw invalid }
    func u32(_ at: Int) -> UInt64 {
        (0..<4).reduce(UInt64(0)) { $0 | UInt64(bytes[at + $1]) << ($1 * 8) }
    }
    func u64(_ at: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[at + $1]) << ($1 * 8) }
    }
    guard bytes.prefix(12) == Data([0x44, 0x42, 0x50, 0x46, 2, 0, 0, 0, 1, 0, 0, 0]), u32(60) == 3 else { throw invalid }
    let count = u32(36), indexSize = u32(44), offset = u64(64), size = UInt64(expectedBytes)
    if count == 0 {
        guard indexSize == 0, offset == 0 else { throw invalid }
    } else {
        guard offset >= 96, offset <= size, indexSize >= 4, indexSize <= size - offset,
              count <= (indexSize - 4) / 20 else { throw invalid }
    }
    try simsCheckSnapshot(url, handle: handle, before: before)
    return bytes
}

private func simsValidateInventory(root: URL, expected: [SimsContentFile], destinationPrefix: String, entryLimit: Int = 100_000) throws -> [SimsCopyItem] {
    let root = try simsDirectory(root)
    let expectedPaths = Set(expected.map(\.path))
    var expectedDirectories: Set<String> = []
    for file in expected {
        var parts = file.path.split(separator: "/").map(String.init)
        parts.removeLast()
        while !parts.isEmpty {
            expectedDirectories.insert(parts.joined(separator: "/"))
            parts.removeLast()
        }
    }
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
    var enumerationError: (any Error)?
    guard let iterator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, error in
        enumerationError = error
        return false
    }) else { throw PortError.invalid("\(root.lastPathComponent) lässt sich nicht lesen.") }
    var paths: Set<String> = []
    var directories: Set<String> = []
    var examined = 0
    for case let enumerated as URL in iterator {
        try Task.checkCancellation()
        examined += 1
        guard examined <= entryLimit else { throw PortError.invalid("Der Inhaltsordner enthält zu viele Einträge.") }
        // Foundation may enumerate /private/var through its /var alias. Resolve
        // ancestors while retaining the leaf so symlinks remain detectable.
        let file = enumerated.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            .appending(path: enumerated.lastPathComponent)
        guard file.path.hasPrefix(root.path + "/") else {
            throw PortError.invalid("Ein Inhaltsordner verweist außerhalb der ausgewählten Quelle.")
        }
        let relative = String(file.path.dropFirst(root.path.count + 1))
        let values = try file.resourceValues(forKeys: keys)
        guard values.isSymbolicLink != true else { throw PortError.invalid("\(relative) ist eine nicht unterstützte Verknüpfung.") }
        if values.isRegularFile == true {
            if file.lastPathComponent == ".DS_Store" || file.lastPathComponent.hasPrefix("._") { continue }
            guard expectedPaths.contains(relative) else { throw PortError.invalid("Unerwartete Datei in \(root.lastPathComponent): \(relative).") }
            paths.insert(relative)
        } else if values.isDirectory == true {
            guard expectedDirectories.contains(relative) else { throw PortError.invalid("Unerwarteter Ordner in \(root.lastPathComponent): \(relative).") }
            directories.insert(relative)
        } else { throw PortError.invalid("\(relative) ist kein regulärer Inhalt.") }
    }
    if let enumerationError { throw enumerationError }
    guard paths == expectedPaths, directories == expectedDirectories else {
        let missing = expectedPaths.subtracting(paths).sorted().prefix(3).joined(separator: ", ")
        throw PortError.invalid("\(root.lastPathComponent) ist unvollständig. Fehlend: \(missing).")
    }
    return try expected.map { file in
        try Task.checkCancellation()
        let url = root.appending(path: file.path)
        guard try simsRegularSize(url) == file.bytes else {
            throw PortError.invalid("\(root.lastPathComponent)/\(file.path) hat nicht die erwartete Größe.")
        }
        if let expectedHash = file.sha256, try simsHashFile(url) != expectedHash {
            throw PortError.invalid("\(root.lastPathComponent)/\(file.path) stimmt nicht mit dem geprüften Inhalt überein.")
        }
        if let expectedHeader = file.header12 {
            let (handle, before) = try simsOpenRegular(url)
            defer { try? handle.close() }
            guard before.st_size == file.bytes else { throw PortError.invalid("\(file.path) hat sich während der Prüfung geändert.") }
            let bytes = try handle.read(upToCount: 12) ?? Data()
            let header = bytes.map { String(format: "%02x", $0) }.joined()
            guard header == expectedHeader else { throw PortError.invalid("\(file.path) enthält keinen passenden Paketkopf.") }
            try simsCheckSnapshot(url, handle: handle, before: before)
        }
        return SimsCopyItem(sourceURL: url, relativeDestination: destinationPrefix + "/" + file.path, expected: file)
    }
}

private func simsParseVersion(_ data: Data) throws -> [String: String] {
    guard !data.isEmpty, data.count <= 16_384 else { throw PortError.invalid("Die Versionsdatei ist leer oder ungewöhnlich groß.") }
    let bytes = Array(data)
    var position = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
    var lines = 0
    var insideVersion = false
    var values: [String: String] = [:]
    while position < bytes.count {
        lines += 1
        guard lines <= 512 else { throw PortError.invalid("Die Versionsdatei enthält zu viele Zeilen.") }
        var start = position
        while position < bytes.count, bytes[position] != 10, bytes[position] != 13 { position += 1 }
        var end = position
        while position < bytes.count, bytes[position] == 10 || bytes[position] == 13 { position += 1 }
        while start < end, bytes[start] == 32 || bytes[start] == 9 { start += 1 }
        while end > start, bytes[end - 1] == 32 || bytes[end - 1] == 9 { end -= 1 }
        if end - start >= 2, bytes[start] == 35, bytes[start + 1] == 60 { break }
        guard bytes[start..<end].allSatisfy({ (32...126).contains($0) || $0 == 9 }) else {
            throw PortError.invalid("Die Versionsdatei enthält nicht unterstützte Textzeichen.")
        }
        let line = String(decoding: bytes[start..<end], as: UTF8.self)
        if line.hasPrefix("[") { insideVersion = line.lowercased() == "[version]"; continue }
        guard insideVersion, !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";"), let equal = line.firstIndex(of: "=") else { continue }
        let key = line[..<equal].trimmingCharacters(in: .whitespaces).lowercased()
        guard ["gameversion", "packversion", "assetsversion", "baseassetsversion"].contains(key) else { continue }
        let value = line[line.index(after: equal)...].trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, value.utf8.count < 128, values[key] == nil else {
            throw PortError.invalid("Die Versionsdatei enthält mehrdeutige oder ungültige Angaben.")
        }
        values[key] = value
    }
    guard !values.isEmpty else { throw PortError.invalid("Die Versionsdatei enthält keine unterstützten Versionsangaben.") }
    return values
}

private func simsValidateVersionFile(_ root: URL, expected: [String: String]) throws {
    let actual = try simsParseVersion(simsReadSmallRegular(root.appending(path: "Version.ini"), limit: 16_384))
    guard expected.allSatisfy({ actual[$0.key] == $0.value }) else {
        throw PortError.invalid("Die Versionsdatei von \(root.lastPathComponent) passt nicht zum Profil.")
    }
}

private func simsValidateManifestShape(_ data: Data) throws {
    let invalid = PortError.invalid("Das Pack-Inventar entspricht nicht dem Format der Laufzeitprüfung.")
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          Set(object.keys) == Set(["schema_version", "content_only", "base_game_version", "base_default_ini_sha256", "packs"]),
          let packs = object["packs"] as? [[String: Any]] else { throw invalid }
    for pack in packs {
        guard Set(pack.keys) == Set(["id", "enum", "full", "delta"]) else { throw invalid }
        for key in ["full", "delta"] {
            if pack[key] is NSNull { continue }
            guard let tree = pack[key] as? [String: Any], Set(tree.keys) == Set(["version", "files"]),
                  let files = tree["files"] as? [[String: Any]] else { throw invalid }
            for file in files {
                guard Set(file.keys) == Set(["path", "bytes", "sha256"]) || Set(file.keys) == Set(["path", "bytes", "header12"]) else {
                    throw invalid
                }
            }
        }
    }
}

private func simsSum(_ values: [Int64]) throws -> Int64 {
    try values.reduce(0) { total, value in
        guard value >= 0 else { throw PortError.invalid("Das Profil enthält eine ungültige Dateigröße.") }
        let (sum, overflow) = total.addingReportingOverflow(value)
        guard !overflow else { throw PortError.invalid("Die Inhaltsmenge überschreitet das unterstützte Größenlimit.") }
        return sum
    }
}

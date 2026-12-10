import Foundation
import CryptoKit
import Darwin

public struct AppInspection: Sendable {
    public let url: URL
    public let name: String
    public let bundleID: String
    public let version: String
    public let platform: String
    public let isDeviceIOS: Bool
    public let fileCount: Int
    public let byteCount: Int
    public let hasSignature: Bool
    public let issues: [String]
}

public struct PackEntry: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let hasDelta: Bool
}

public struct ExportEvent: Sendable {
    public let stage: String
    public let message: String
    public let completedBytes: Int64?
    public let totalBytes: Int64?
    public init(stage: String, message: String, completedBytes: Int64? = nil, totalBytes: Int64? = nil) {
        self.stage = stage
        self.message = message
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
    }
}

public enum PortError: LocalizedError, Sendable {
    case invalid(String)
    case command(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let message), .command(let message): message
        }
    }
}

/// File inspection and packaging only. Packaging is not native platform conversion
/// and cannot establish successful device execution or third-party signing.
public actor PortEngine {
    public init() {}

    public func inspect(app: URL) throws -> AppInspection {
        try inspectBundle(app).inspection
    }

    public func scanPacks(at root: URL) throws -> [PackEntry] {
        let selection = try directory(root)
        let fm = FileManager.default
        let nestedPacks = selection.appending(path: "The Sims 4 Packs")
        let root = fm.fileExists(atPath: nestedPacks.path) ? try directory(nestedPacks) : selection
        let deltaCandidates = [root.appending(path: "Delta"), selection.appending(path: "Delta"),
                               root.deletingLastPathComponent().appending(path: "Delta")]
        // Delta may be inside the selection or beside a selected packs folder.
        // Only direct, regular directories are accepted; links are not followed.
        let deltaRoots = deltaCandidates.filter { candidate in
            guard let values = try? candidate.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }
        let children = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return try children.filter { $0.lastPathComponent.range(of: "^(EP|GP|SP|FP)[0-9]{2,3}$", options: .regularExpression) != nil }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .compactMap { child in
                let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true else { return nil }
                guard values.isSymbolicLink != true else {
                    throw PortError.invalid("Der Pack-Ordner \(child.lastPathComponent) ist eine Verknüpfung. Bitte einen regulären Ordner auswählen.")
                }
                let hasDelta = deltaRoots.contains { deltaRoot in
                    let delta = deltaRoot.appending(path: child.lastPathComponent)
                    let values = try? delta.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    return values?.isDirectory == true && values?.isSymbolicLink != true
                }
                return PackEntry(id: child.lastPathComponent, name: child.lastPathComponent,
                                 hasDelta: hasDelta)
            }
    }

    public func export(app: URL, to destination: URL,
                       onProgress: @escaping @Sendable (ExportEvent) -> Void) async throws -> URL {
        try Task.checkCancellation()
        onProgress(.init(stage: "Prüfen", message: "App-Struktur und iOS-Binärdateien prüfen …"))
        let inspected = try inspectBundle(app)
        guard inspected.inspection.isDeviceIOS else {
            throw PortError.invalid("Diese App ist kein vollständiges iOS-Geräte-Bundle. Eine macOS-App benötigt zuerst ein passendes Portierungsrezept; Umbenennen oder Verpacken allein konvertiert sie nicht.")
        }
        guard inspected.inspection.issues.isEmpty else {
            throw PortError.invalid(inspected.inspection.issues.joined(separator: "\n"))
        }
        guard ["ipa", "zip"].contains(destination.pathExtension.lowercased()) else {
            throw PortError.invalid("Bitte .ipa oder .zip als Dateiendung verwenden.")
        }
        let fm = FileManager.default
        let parent = try directory(destination.deletingLastPathComponent())
        let output = parent.appending(path: destination.lastPathComponent)
        guard !isWithin(parent, root: inspected.inspection.url) else {
            throw PortError.invalid("Das Exportziel darf nicht innerhalb der ausgewählten App liegen.")
        }
        guard !fm.fileExists(atPath: output.path) && !isSymlink(output) else {
            throw PortError.invalid("Die Zieldatei existiert bereits. Bitte einen neuen Namen wählen.")
        }
        // Important-usage capacity can report zero when its storage service is
        // unavailable. Actual filesystem free bytes remain usable in that case.
        let available = (try? fm.attributesOfFileSystem(forPath: parent.path)[.systemFreeSize] as? NSNumber)?.int64Value
        let required = Int64(inspected.inspection.byteCount) * 2 + 64 * 1_024 * 1_024
        if let available, available < required {
            throw PortError.invalid("Am Exportziel sind mindestens \(ByteCountFormatter.string(fromByteCount: required, countStyle: .file)) freier Speicher erforderlich.")
        }
        onProgress(.init(stage: "Prüfen", message: "Dateiinhalte als SHA-256-Snapshot erfassen …"))
        let sourceManifest = try fileManifest(inspected.entries, root: inspected.inspection.url)

        // A private staging directory on the destination volume makes publication
        // atomic without ever replacing an existing output or the user's source.
        let stage = parent.appending(path: ".porttoios-\(UUID().uuidString)")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let payload = stage.appending(path: "Payload")
        try fm.createDirectory(at: payload, withIntermediateDirectories: false)
        let stagedApp = payload.appending(path: inspected.inspection.url.lastPathComponent)
        onProgress(.init(stage: "Vorbereiten", message: "\(inspected.inspection.fileCount) Dateien in eine Arbeitskopie übernehmen …"))
        try await command("/usr/bin/ditto", ["--norsrc", "--noextattr", inspected.inspection.url.path, stagedApp.path])
        try Task.checkCancellation()
        // Reinspect after copying so changed inputs and unexpected bundle layouts
        // cannot slip through the initial validation.
        let staged = try inspectBundle(stagedApp)
        guard staged.inspection.isDeviceIOS && staged.inspection.issues.isEmpty,
              staged.inspection.fileCount == inspected.inspection.fileCount,
              staged.inspection.byteCount == inspected.inspection.byteCount,
              staged.inspection.bundleID == inspected.inspection.bundleID,
              staged.inspection.version == inspected.inspection.version,
              try fileManifest(staged.entries, root: stagedApp) == sourceManifest else {
            throw PortError.invalid("Die Quelle hat sich während des Kopierens geändert. Bitte erneut prüfen und exportieren.")
        }

        return try await finalizeStagedIOSApp(stagedApp: stagedApp, stage: stage, output: output, onProgress: onProgress)
    }
}

func finalizeStagedIOSApp(stagedApp: URL, stage: URL, output: URL,
                          onProgress: @escaping @Sendable (ExportEvent) -> Void) async throws -> URL {
    let fm = FileManager.default
    let payload = stage.appending(path: "Payload")
    let (staged, unsigned) = try await prepareUnsignedStagedIOSApp(stagedApp: stagedApp, onProgress: onProgress)
    let archive = stage.appending(path: "Export.zip")
    onProgress(.init(stage: "Verpacken", message: "Payload als unsigniertes IPA-Archiv komprimieren …"))
    let monitor = Task.detached(priority: .utility) {
        var lastBytes: Int64 = -1
        while !Task.isCancelled {
            if let bytes = (try? FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? NSNumber)?.int64Value,
               bytes >= 0, bytes != lastBytes {
                lastBytes = bytes
                onProgress(.init(stage: "Verpacken", message: "Archiv wird geschrieben", completedBytes: bytes))
            }
            try? await Task.sleep(for: .milliseconds(750))
        }
    }
    do {
        try await command("/usr/bin/ditto", ["-c", "-k", "--keepParent", "--norsrc", "--noextattr", payload.path, archive.path])
    } catch {
        monitor.cancel()
        await monitor.value
        throw error
    }
    monitor.cancel()
    await monitor.value
    try Task.checkCancellation()
    onProgress(.init(stage: "Verifizieren", message: "Archivintegrität und Payload-Struktur prüfen …"))
    // ditto stores UTF-8 bytes but may omit the ZIP UTF-8 flag. Validate the
    // directory directly and mark those names in both headers before export.
    let names = try ZIPDirectory.validateAndMarkUTF8(archive)
    try await command("/usr/bin/unzip", ["-tqq", archive.path])
    let prefix = "Payload/\(stagedApp.lastPathComponent)/"
    let expectedFiles = Set(unsigned.entries.filter { !$0.directory }.map { prefix + String($0.url.path.dropFirst(stagedApp.path.count + 1)) })
    let actualFiles = Set(names.filter { !$0.hasSuffix("/") })
    guard actualFiles == expectedFiles else {
        let missing = expectedFiles.subtracting(actualFiles).sorted().prefix(4).joined(separator: ", ")
        let extra = actualFiles.subtracting(expectedFiles).sorted().prefix(4).joined(separator: ", ")
        throw PortError.invalid("Archivinhalt stimmt nicht mit der Arbeitskopie überein. Fehlend: \(missing). Unerwartet: \(extra).")
    }
    guard !names.isEmpty, Set(names).count == names.count,
          names.allSatisfy({ name in
              (name == "Payload/" || name.hasPrefix(prefix)) &&
              !name.split(separator: "/").contains("..") &&
              !name.contains("_CodeSignature/") && !name.hasSuffix("embedded.mobileprovision")
          }),
          names.contains(prefix + "Info.plist"),
          names.contains(prefix + staged.executableName) else {
        throw PortError.invalid("Das fertige Archiv hat eine unerwartete Struktur; es wurde nichts veröffentlicht.")
    }
    try Task.checkCancellation()
    // Hard-link creation fails atomically if another writer creates the chosen
    // destination. It cannot clobber an existing artifact as rename could.
    try fm.linkItem(at: archive, to: output)
    onProgress(.init(stage: "Fertig", message: "\(output.lastPathComponent) wurde geprüft und exportiert. Separates Signieren und ein Gerätetest stehen noch aus."))
    return output
}

func finalizeStagedIOSAppBundle(stagedApp: URL, output: URL,
                                onProgress: @escaping @Sendable (ExportEvent) -> Void) async throws -> URL {
    _ = try await prepareUnsignedStagedIOSApp(stagedApp: stagedApp, onProgress: onProgress)
    try Task.checkCancellation()
    onProgress(.init(stage: "Verifizieren", message: "Unsigniertes iOS-App-Bundle prüfen …"))
    try Task.checkCancellation()
    // RENAME_EXCL publishes the complete directory in one step and never replaces
    // a destination created by another process after the initial existence check.
    let status = stagedApp.path.withCString { source in
        output.path.withCString { target in
            renameatx_np(AT_FDCWD, source, AT_FDCWD, target, UInt32(RENAME_EXCL))
        }
    }
    guard status == 0 else {
        throw PortError.invalid("Das App-Bundle konnte nicht ohne Überschreiben veröffentlicht werden (\(String(cString: strerror(errno)))).")
    }
    onProgress(.init(stage: "Fertig", message: "\(output.lastPathComponent) wurde geprüft und unsigniert exportiert. Separates Signieren und ein Gerätetest stehen noch aus."))
    return output
}

private func prepareUnsignedStagedIOSApp(stagedApp: URL,
                                         onProgress: @escaping @Sendable (ExportEvent) -> Void) async throws -> (BundleInspection, BundleInspection) {
    let fm = FileManager.default
    let staged = try inspectBundle(stagedApp)
    guard staged.inspection.isDeviceIOS && staged.inspection.issues.isEmpty else {
        throw PortError.invalid("Die Arbeitskopie ist kein gültiges iOS-Geräte-Bundle.")
    }
    onProgress(.init(stage: "Signatur", message: "Vorhandene Signaturen ausschließlich aus der Arbeitskopie entfernen …"))
    for binary in staged.machos where binary.signed {
        try Task.checkCancellation()
        try await command("/usr/bin/codesign", ["--remove-signature", binary.url.path])
    }
    for entry in staged.entries.sorted(by: { $0.url.path.count > $1.url.path.count }) {
        if entry.url.lastPathComponent == "_CodeSignature" || entry.url.lastPathComponent == "embedded.mobileprovision" {
            if fm.fileExists(atPath: entry.url.path) { try fm.removeItem(at: entry.url) }
        }
    }
    let unsigned = try inspectBundle(stagedApp)
    guard unsigned.inspection.isDeviceIOS, unsigned.inspection.issues.isEmpty,
          !unsigned.inspection.hasSignature, unsigned.machos.allSatisfy({ !$0.signed }) else {
        throw PortError.invalid("Die Arbeitskopie enthält noch Signaturdaten; es wurde nichts veröffentlicht.")
    }
    return (staged, unsigned)
}

struct FileEntry {
    let url: URL
    let bytes: Int
    let regular: Bool
    let directory: Bool
}

struct BinaryEntry {
    let url: URL
    let signed: Bool
}

struct BundleInspection {
    let inspection: AppInspection
    let entries: [FileEntry]
    let machos: [BinaryEntry]
    let executableName: String
}

func directory(_ url: URL) throws -> URL {
    guard url.isFileURL else { throw PortError.invalid("Bitte einen lokalen Ordner auswählen.") }
    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink != true else {
        throw PortError.invalid("Bitte einen regulären Ordner statt einer Verknüpfung auswählen.")
    }
    return url.standardizedFileURL.resolvingSymlinksInPath()
}

func isSymlink(_ url: URL) -> Bool {
    (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
}

func isWithin(_ url: URL, root: URL) -> Bool {
    let path = url.standardizedFileURL.path
    return path == root.path || path.hasPrefix(root.path + "/")
}

func enumerate(_ root: URL) throws -> [FileEntry] {
    let fm = FileManager.default
    var walkingError: (any Error)?
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
    guard let iterator = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, error in
        walkingError = error
        return false
    }) else { throw PortError.invalid("Der App-Inhalt lässt sich nicht lesen.") }
    var result: [FileEntry] = []
    for case let enumerated as URL in iterator {
        // Foundation may enumerate /var as /private/var even when resolving the
        // root returns /var. Normalize the parent without dereferencing a link's
        // own leaf, so relative names and link identities stay correct.
        let file = enumerated.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            .appending(path: enumerated.lastPathComponent)
        try Task.checkCancellation()
        guard result.count < 50_000 else { throw PortError.invalid("Das Bundle enthält mehr als 50.000 Einträge und kann hier nicht geprüft werden.") }
        let relative = String(file.path.dropFirst(root.path.count + 1))
        guard relative.utf8.count < 1_024 && !relative.contains("\n") && !relative.contains("\r") else {
            throw PortError.invalid("Das Bundle enthält einen nicht unterstützten Dateinamen.")
        }
        let values = try file.resourceValues(forKeys: keys)
        if values.isSymbolicLink == true {
            let resolved = file.resolvingSymlinksInPath()
            guard isWithin(resolved, root: root), fm.fileExists(atPath: resolved.path) else {
                throw PortError.invalid("Die Verknüpfung \(relative) zeigt außerhalb der App oder auf ein fehlendes Ziel.")
            }
            result.append(FileEntry(url: file, bytes: 0, regular: false, directory: false))
        } else if values.isRegularFile == true {
            result.append(FileEntry(url: file, bytes: values.fileSize ?? 0, regular: true, directory: false))
        } else if values.isDirectory == true {
            result.append(FileEntry(url: file, bytes: 0, regular: false, directory: true))
        } else {
            throw PortError.invalid("\(relative) ist keine reguläre Datei oder ein Ordner.")
        }
    }
    if let walkingError { throw walkingError }
    return result
}

func fileManifest(_ entries: [FileEntry], root: URL) throws -> [String: String] {
    var manifest: [String: String] = [:]
    for entry in entries {
        try Task.checkCancellation()
        let relative = String(entry.url.path.dropFirst(root.path.count + 1))
        if entry.directory {
            manifest[relative] = "directory"
        } else if !entry.regular {
            manifest[relative] = "link:" + (try FileManager.default.destinationOfSymbolicLink(atPath: entry.url.path))
        } else {
            let handle = try FileHandle(forReadingFrom: entry.url)
            defer { try? handle.close() }
            var hash = SHA256()
            var length = 0
            try forEachFileChunk(handle) { chunk in
                hash.update(data: chunk)
                length += chunk.count
            }
            guard length == entry.bytes else {
                throw PortError.invalid("Die Datei \(relative) hat sich während der Prüfung geändert.")
            }
            manifest[relative] = "file:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }
    return manifest
}

func inspectBundle(_ app: URL) throws -> BundleInspection {
    let root = try directory(app)
    guard root.pathExtension.lowercased() == "app", !root.lastPathComponent.contains("\n"), !root.lastPathComponent.contains("\r") else {
        throw PortError.invalid("Bitte ein .app-Bundle auswählen.")
    }
    let fm = FileManager.default
    let desktop = fm.fileExists(atPath: root.appending(path: "Contents/Info.plist").path)
    let plistURL = root.appending(path: desktop ? "Contents/Info.plist" : "Info.plist")
    guard isWithin(plistURL.resolvingSymlinksInPath(), root: root) else {
        throw PortError.invalid("Die Info.plist liegt außerhalb des App-Bundles.")
    }
    let plistSize = try plistURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard plistSize > 0 && plistSize <= 1_048_576 else { throw PortError.invalid("Die Info.plist ist leer oder ungewöhnlich groß.") }
    let data = try Data(contentsOf: plistURL)
    guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let executable = plist["CFBundleExecutable"] as? String,
          !executable.isEmpty, executable != ".", executable != "..", !executable.contains("/"), !executable.contains("\\"),
          !executable.contains("\n"), !executable.contains("\r"), !executable.contains("\0") else {
        throw PortError.invalid("In der Info.plist fehlt ein sicherer, gültiger Name für die Programmdatei.")
    }
    let binary = root.appending(path: desktop ? "Contents/MacOS/\(executable)" : executable)
    guard isWithin(binary.resolvingSymlinksInPath(), root: root) else { throw PortError.invalid("Die Programmdatei liegt außerhalb des App-Bundles.") }
    let binaryValues = try binary.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
    guard binaryValues.isRegularFile == true else { throw PortError.invalid("Die Programmdatei ist keine reguläre Datei.") }
    guard let main = try MachO.read(binary), !main.isEmpty, main.allSatisfy({ $0.fileType == 2 && $0.hasExecutableLayout }) else {
        throw PortError.invalid("Die Hauptdatei ist keine unterstützte ausführbare Mach-O-Datei.")
    }
    let entries = try enumerate(root)
    var binaries: [BinaryEntry] = []
    var incompatible: [String] = []
    for entry in entries where entry.regular {
        if let slices = try MachO.read(entry.url) {
            binaries.append(BinaryEntry(url: entry.url, signed: slices.contains(where: \.signed)))
            if !slices.allSatisfy(\.isDeviceIOS) {
                incompatible.append(String(entry.url.path.dropFirst(root.path.count + 1)))
            }
        }
    }
    var issues: [String] = []
    let executablePermissions = try fm.attributesOfItem(atPath: binary.resolvingSymlinksInPath().path)[.posixPermissions] as? NSNumber
    if (executablePermissions?.intValue ?? 0) & 0o111 == 0 {
        issues.append("Die Hauptdatei besitzt keine Ausführungsberechtigung.")
    }
    let mainIsIOS = main.allSatisfy(\.isDeviceIOS) && !desktop
    if mainIsIOS && !incompatible.isEmpty {
        issues.append("\(incompatible.count) Binärdatei(en) passen nicht eindeutig zu iOS-Geräten: \(incompatible.prefix(4).joined(separator: ", ")).")
    }
    let identifier = plist["CFBundleIdentifier"] as? String ?? ""
    if identifier.isEmpty { issues.append("Die Bundle-ID fehlt.") }
    if let values = plist["CFBundleSupportedPlatforms"] as? [String], mainIsIOS && !values.contains("iPhoneOS") {
        issues.append("Die unterstützte Plattform in der Info.plist ist nicht iPhoneOS.")
    }
    let signatures = binaries.contains(where: \.signed) || entries.contains { ["_CodeSignature", "embedded.mobileprovision"].contains($0.url.lastPathComponent) }
    let platforms = Set(main.map(\.platformName)).sorted().joined(separator: " / ")
    let inspection = AppInspection(url: root,
        name: plist["CFBundleDisplayName"] as? String ?? plist["CFBundleName"] as? String ?? root.deletingPathExtension().lastPathComponent,
        bundleID: identifier,
        version: plist["CFBundleShortVersionString"] as? String ?? plist["CFBundleVersion"] as? String ?? "Unbekannt",
        platform: platforms, isDeviceIOS: mainIsIOS && incompatible.isEmpty,
        fileCount: entries.filter(\.regular).count, byteCount: entries.reduce(0) { $0 + $1.bytes },
        hasSignature: signatures, issues: issues)
    return BundleInspection(inspection: inspection, entries: entries, machos: binaries, executableName: executable)
}

private enum MachO {
    struct Slice {
        let cpu: UInt32
        let fileType: UInt32
        let platform: UInt32?
        let signed: Bool
        let hasExecutableLayout: Bool
        var isDeviceIOS: Bool { platform == 2 && (cpu == 12 || cpu == 0x0100_000C) }
        var platformName: String {
            switch platform {
            case 1: "macOS"
            case 2: isDeviceIOS ? "iOS" : "iOS / nicht unterstützte Architektur"
            case 3: "tvOS"
            case 4: "watchOS"
            case 6: "Mac Catalyst"
            case 7: "iOS-Simulator"
            case 11: "visionOS"
            default: "Unbekannt"
            }
        }
    }

    static func read(_ url: URL) throws -> [Slice]? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let prefix = try handle.read(upToCount: 4), prefix.count == 4 else { return nil }
        let magic = Array(prefix)
        let known: [[UInt8]] = [[0xCF,0xFA,0xED,0xFE],[0xCE,0xFA,0xED,0xFE],[0xFE,0xED,0xFA,0xCF],[0xFE,0xED,0xFA,0xCE],
                                [0xCA,0xFE,0xBA,0xBE],[0xCA,0xFE,0xBA,0xBF],[0xBE,0xBA,0xFE,0xCA],[0xBF,0xBA,0xFE,0xCA]]
        guard known.contains(magic) else { return nil }
        let data = try mapRegularFileReadOnly(url)
        let malformed = PortError.invalid("Beschädigte oder nicht unterstützte Mach-O-Struktur: \(url.lastPathComponent).")
        func u32(_ at: Int, little: Bool) throws -> UInt32 {
            guard at >= 0, at <= data.count - 4 else { throw malformed }
            return (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[at + $1]) << ((little ? $1 : 3 - $1) * 8) }
        }
        func u64(_ at: Int, little: Bool) throws -> UInt64 {
            guard at >= 0, at <= data.count - 8 else { throw malformed }
            return (0..<8).reduce(UInt64(0)) { $0 | UInt64(data[at + $1]) << ((little ? $1 : 7 - $1) * 8) }
        }
        func thin(_ offset: Int, size: Int) throws -> Slice {
            guard offset >= 0, size >= 28, offset <= data.count - size else { throw malformed }
            let m = try u32(offset, little: true)
            guard [0xFEEDFACF,0xFEEDFACE,0xCFFAEDFE,0xCEFAEDFE].contains(m) else { throw malformed }
            let little = m == 0xFEEDFACF || m == 0xFEEDFACE
            let is64 = m == 0xFEEDFACF || m == 0xCFFAEDFE
            let header = is64 ? 32 : 28
            let cpu = try u32(offset + 4, little: little)
            let fileType = try u32(offset + 12, little: little)
            let count = Int(try u32(offset + 16, little: little))
            let commandBytes = Int(try u32(offset + 20, little: little))
            guard size >= header, count > 0, count <= 10_000,
                  commandBytes >= count * 8, commandBytes <= size - header else { throw malformed }
            var cursor = offset + header
            let end = cursor + commandBytes
            var platform: UInt32?
            var signed = false
            var executableSegments: [Range<UInt64>] = []
            var entryOffset: UInt64?
            var hasLegacyThread = false
            for _ in 0..<count {
                guard cursor <= end - 8 else { throw malformed }
                let command = try u32(cursor, little: little)
                let length = Int(try u32(cursor + 4, little: little))
                guard length >= 8, length % 4 == 0, length <= end - cursor else { throw malformed }
                var detected: UInt32?
                if command == 0x32 {
                    guard length >= 24 else { throw malformed }
                    detected = try u32(cursor + 8, little: little)
                    let tools = Int(try u32(cursor + 20, little: little))
                    guard tools <= (length - 24) / 8 else { throw malformed }
                } else if command == 0x25 {
                    guard length >= 16 else { throw malformed }
                    detected = (cpu == 12 || cpu == 0x0100_000C) ? 2 : 7
                } else if command == 0x24 {
                    guard length >= 16 else { throw malformed }
                    detected = 1
                } else if command == 0x1D {
                    guard length >= 16 else { throw malformed }
                    let start = Int(try u32(cursor + 8, little: little))
                    let bytes = Int(try u32(cursor + 12, little: little))
                    guard start >= 0, bytes > 0, start <= size - bytes else { throw malformed }
                    signed = true
                } else if command == 0x19 {
                    guard length >= 72 else { throw malformed }
                    let fileOffset = try u64(cursor + 40, little: little)
                    let fileBytes = try u64(cursor + 48, little: little)
                    let sections = Int(try u32(cursor + 64, little: little))
                    guard sections <= (length - 72) / 80,
                          fileOffset <= UInt64(size), fileBytes <= UInt64(size) - fileOffset else { throw malformed }
                    let initialProtection = try u32(cursor + 60, little: little)
                    if initialProtection & 4 != 0 && fileBytes > 0 {
                        executableSegments.append(fileOffset..<(fileOffset + fileBytes))
                    }
                } else if command == 0x1 {
                    guard length >= 56 else { throw malformed }
                    let fileOffset = UInt64(try u32(cursor + 32, little: little))
                    let fileBytes = UInt64(try u32(cursor + 36, little: little))
                    let sections = Int(try u32(cursor + 48, little: little))
                    guard sections <= (length - 56) / 68,
                          fileOffset <= UInt64(size), fileBytes <= UInt64(size) - fileOffset else { throw malformed }
                    let initialProtection = try u32(cursor + 44, little: little)
                    if initialProtection & 4 != 0 && fileBytes > 0 {
                        executableSegments.append(fileOffset..<(fileOffset + fileBytes))
                    }
                } else if command == 0x80000028 {
                    guard length >= 24, entryOffset == nil else { throw malformed }
                    entryOffset = try u64(cursor + 8, little: little)
                } else if command == 0x5 {
                    guard length > 16 else { throw malformed }
                    hasLegacyThread = true
                }
                if let detected {
                    if let platform, platform != detected { throw malformed }
                    platform = detected
                }
                cursor += length
            }
            guard cursor == end else { throw malformed }
            let hasEntry = entryOffset.map { entry in executableSegments.contains { $0.contains(entry) } } ?? hasLegacyThread
            return Slice(cpu: cpu, fileType: fileType, platform: platform, signed: signed,
                         hasExecutableLayout: !executableSegments.isEmpty && hasEntry)
        }
        let isFat = magic == [0xCA,0xFE,0xBA,0xBE] || magic == [0xCA,0xFE,0xBA,0xBF] || magic == [0xBE,0xBA,0xFE,0xCA] || magic == [0xBF,0xBA,0xFE,0xCA]
        guard isFat else { return [try thin(0, size: data.count)] }
        let little = magic[0] == 0xBE || magic[0] == 0xBF
        let wide = magic == [0xCA,0xFE,0xBA,0xBF] || magic == [0xBF,0xBA,0xFE,0xCA]
        let count = Int(try u32(4, little: little))
        let recordSize = wide ? 32 : 20
        guard count > 0, count <= 32, data.count >= 8 + count * recordSize else { throw malformed }
        var result: [Slice] = []
        var ranges: [Range<Int>] = []
        for index in 0..<count {
            let position = 8 + index * recordSize
            let rawOffset = wide ? try u64(position + 8, little: little) : UInt64(try u32(position + 8, little: little))
            let rawSize = wide ? try u64(position + 16, little: little) : UInt64(try u32(position + 12, little: little))
            guard rawOffset <= UInt64(Int.max), rawSize <= UInt64(Int.max) else { throw malformed }
            let offset = Int(rawOffset), size = Int(rawSize)
            guard offset >= 8 + count * recordSize, size > 0, offset <= data.count - size else { throw malformed }
            let range = offset..<(offset + size)
            guard !ranges.contains(where: { $0.overlaps(range) }) else { throw malformed }
            ranges.append(range)
            let slice = try thin(offset, size: size)
            guard slice.cpu == (try u32(position, little: little)) else { throw malformed }
            result.append(slice)
        }
        return result
    }
}

enum ZIPDirectory {
    /// Reads only ZIP metadata through a memory mapping; does not decompress or
    /// load game resources into memory. Multi-volume/encrypted archives are refused.
    static func validateAndMarkUTF8(_ url: URL, markUTF8: Bool = true, requireRegularEntries: Bool = false) throws -> [String] {
        let data = try mapRegularFileReadOnly(url)
        let invalid = PortError.invalid("Das erzeugte ZIP besitzt eine beschädigte oder nicht unterstützte Verzeichnisstruktur.")
        func u16(_ offset: Int) throws -> UInt16 {
            guard offset >= 0, offset <= data.count - 2 else { throw invalid }
            return UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
        }
        func u32(_ offset: Int) throws -> UInt32 {
            guard offset >= 0, offset <= data.count - 4 else { throw invalid }
            return (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[offset + $1]) << ($1 * 8) }
        }
        func u64(_ offset: Int) throws -> UInt64 {
            guard offset >= 0, offset <= data.count - 8 else { throw invalid }
            return (0..<8).reduce(UInt64(0)) { $0 | UInt64(data[offset + $1]) << ($1 * 8) }
        }
        func bounded(_ value: UInt64) throws -> Int {
            guard value <= UInt64(data.count) else { throw invalid }
            return Int(value)
        }
        guard data.count >= 22 else { throw invalid }
        var end: Int?
        for offset in stride(from: data.count - 22, through: max(0, data.count - 65_557), by: -1) {
            if try u32(offset) == 0x06054B50,
               offset + 22 + Int(try u16(offset + 20)) == data.count {
                end = offset
                break
            }
        }
        guard let end, try u16(end + 4) == 0, try u16(end + 6) == 0 else { throw invalid }
        let regularCount = try u16(end + 10)
        guard try u16(end + 8) == regularCount else { throw invalid }
        let regularSize = try u32(end + 12)
        let regularOffset = try u32(end + 16)
        var count = UInt64(regularCount)
        var directorySize = UInt64(regularSize)
        var directoryOffset = UInt64(regularOffset)
        if regularCount == .max || regularSize == .max || regularOffset == .max {
            let locator = end - 20
            guard locator >= 0, try u32(locator) == 0x07064B50,
                  try u32(locator + 4) == 0, try u32(locator + 16) == 1 else { throw invalid }
            let zip64 = try bounded(u64(locator + 8))
            guard zip64 <= locator - 56, try u32(zip64) == 0x06064B50,
                  try u64(zip64 + 4) >= 44,
                  try u64(zip64 + 4) <= UInt64(locator - zip64 - 12),
                  try u32(zip64 + 16) == 0, try u32(zip64 + 20) == 0 else { throw invalid }
            count = try u64(zip64 + 32)
            guard try u64(zip64 + 24) == count else { throw invalid }
            directorySize = try u64(zip64 + 40)
            directoryOffset = try u64(zip64 + 48)
        }
        guard count > 0, count <= 50_010,
              directoryOffset <= UInt64(end), directorySize <= UInt64(end) - directoryOffset else { throw invalid }
        var cursor = try bounded(directoryOffset)
        let directoryEnd = cursor + (try bounded(directorySize))
        var names: [String] = []
        var patches: [(Int, UInt16)] = []
        for _ in 0..<count {
            try Task.checkCancellation()
            guard cursor <= directoryEnd - 46, try u32(cursor) == 0x02014B50 else { throw invalid }
            let flags = try u16(cursor + 8)
            if requireRegularEntries {
                let fileType = (try u32(cursor + 38) >> 16) & 0xF000
                guard [UInt32(0), 0x8000, 0x4000].contains(fileType) else { throw invalid }
            }
            guard flags & 1 == 0 else { throw invalid }
            let nameLength = Int(try u16(cursor + 28))
            let extraLength = Int(try u16(cursor + 30))
            let commentLength = Int(try u16(cursor + 32))
            let recordLength = 46 + nameLength + extraLength + commentLength
            guard nameLength > 0, recordLength <= directoryEnd - cursor else { throw invalid }
            let nameBytes = data[(cursor + 46)..<(cursor + 46 + nameLength)]
            guard let name = String(data: nameBytes, encoding: .utf8), !name.contains("\0") else { throw invalid }
            let compressed = try u32(cursor + 20)
            let uncompressed = try u32(cursor + 24)
            let standardLocalOffset = try u32(cursor + 42)
            let disk = try u16(cursor + 34)
            guard disk == 0 || disk == .max else { throw invalid }
            var localOffset = UInt64(standardLocalOffset)
            if standardLocalOffset == .max || disk == .max {
                var extra = cursor + 46 + nameLength
                let extraEnd = extra + extraLength
                var zip64Found = false
                while extra < extraEnd {
                    guard extra <= extraEnd - 4 else { throw invalid }
                    let type = try u16(extra)
                    let size = Int(try u16(extra + 2))
                    guard size <= extraEnd - extra - 4 else { throw invalid }
                    if type == 1 {
                        var field = extra + 4
                        let fieldEnd = field + size
                        if uncompressed == .max { field += 8 }
                        if compressed == .max { field += 8 }
                        if standardLocalOffset == .max {
                            guard field <= fieldEnd - 8 else { throw invalid }
                            localOffset = try u64(field)
                            field += 8
                        }
                        if disk == .max {
                            guard field <= fieldEnd - 4, try u32(field) == 0 else { throw invalid }
                        }
                        zip64Found = true
                        break
                    }
                    extra += 4 + size
                }
                guard zip64Found else { throw invalid }
            } else if disk != 0 { throw invalid }
            let local = try bounded(localOffset)
            guard local <= Int(directoryOffset) - 30, try u32(local) == 0x04034B50,
                  try u16(local + 6) == flags, Int(try u16(local + 26)) == nameLength,
                  local + 30 + nameLength <= Int(directoryOffset),
                  data[(local + 30)..<(local + 30 + nameLength)] == nameBytes else { throw invalid }
            names.append(name)
            patches.append((cursor + 8, flags | 0x0800))
            patches.append((local + 6, flags | 0x0800))
            cursor += recordLength
        }
        guard cursor == directoryEnd else { throw invalid }
        guard markUTF8 else { return names }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        for (offset, flags) in patches {
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: Data([UInt8(truncatingIfNeeded: flags), UInt8(truncatingIfNeeded: flags >> 8)]))
        }
        try handle.synchronize()
        return names
    }
}

private final class CommandState: @unchecked Sendable {
    private let lock = NSLock()
    private var running: Process?
    private var cancelled = false
    func start(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
        try process.run()
        running = process
    }
    func cancel() {
        lock.lock()
        cancelled = true
        if let running, running.isRunning { running.terminate() }
        lock.unlock()
    }
    func finish() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        running = nil
        return cancelled
    }
}

@discardableResult
func command(_ executable: String, _ arguments: [String], maximumOutput: Int = 131_072) async throws -> String {
    let state = CommandState()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let process = Process()
                    let pipe = Pipe()
                    process.executableURL = URL(fileURLWithPath: executable)
                    process.arguments = arguments
                    process.standardOutput = pipe
                    process.standardError = pipe
                    var environment = ProcessInfo.processInfo.environment
                    environment["COPYFILE_DISABLE"] = "1"
                    // The system unzip replaces non-ASCII names with '?' under
                    // the C locale. Preserve original Unicode archive names.
                    environment["LC_ALL"] = "en_US.UTF-8"
                    environment["LANG"] = "en_US.UTF-8"
                    process.environment = environment
                    try state.start(process)
                    try? pipe.fileHandleForWriting.close()
                    var data = Data()
                    var truncated = false
                    while let chunk = try pipe.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
                        if data.count <= maximumOutput - chunk.count { data.append(chunk) }
                        else { truncated = true }
                    }
                    process.waitUntilExit()
                    let cancelled = state.finish()
                    if cancelled { throw CancellationError() }
                    guard !truncated else { throw PortError.command("Die Werkzeugausgabe überschreitet das sichere Größenlimit.") }
                    let output = String(decoding: data, as: UTF8.self)
                    guard process.terminationStatus == 0 else {
                        throw PortError.command("\(URL(fileURLWithPath: executable).lastPathComponent) meldet einen Fehler (\(process.terminationStatus)). \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
                    }
                    continuation.resume(returning: output)
                } catch {
                    state.cancel()
                    _ = state.finish()
                    continuation.resume(throwing: error)
                }
            }
        }
    } onCancel: { state.cancel() }
}

import CryptoKit
import Darwin
import Foundation
import PortCore

/// User paths are separate from binary compatibility profiles and game saves.
struct InstallationProfile: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var accountLabel: String
    var appPath: String
    var packsPath: String
    var statePath: String
    var localDisplayName: String

    init(id: UUID, name: String, accountLabel: String, appPath: String, packsPath: String,
         statePath: String, localDisplayName: String = SimsLocalDisplayName.defaultValue) {
        self.id = id
        self.name = name
        self.accountLabel = accountLabel
        self.appPath = appPath
        self.packsPath = packsPath
        self.statePath = statePath
        self.localDisplayName = localDisplayName
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, accountLabel, appPath, packsPath, statePath, localDisplayName
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(UUID.self, forKey: .id)
        name = try value.decode(String.self, forKey: .name)
        accountLabel = try value.decode(String.self, forKey: .accountLabel)
        appPath = try value.decode(String.self, forKey: .appPath)
        packsPath = try value.decode(String.self, forKey: .packsPath)
        statePath = try value.decode(String.self, forKey: .statePath)
        localDisplayName = try value.decodeIfPresent(String.self, forKey: .localDisplayName) ?? SimsLocalDisplayName.defaultValue
    }

    var controllerArguments: [String] { ["--app", appPath, "--state-dir", statePath, "--packs-dir", packsPath] }

    static func normalize(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }
    static func installationKey(_ path: String) -> String {
        let url = URL(fileURLWithPath: normalize(path)).resolvingSymlinksInPath()
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" { probe.deleteLastPathComponent() }
        let sensitive = (try? probe.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames ?? true
        let value = url.path.precomposedStringWithCanonicalMapping
        return sensitive ? value : value.lowercased()
    }
    static func defaultPacks(for appPath: String) -> String {
        URL(fileURLWithPath: normalize(appPath)).deletingLastPathComponent().appendingPathComponent("The Sims 4 Packs").path
    }
    static func defaultState(for appPath: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        let app = normalize(appPath)
        if installationKey(app) == installationKey("/Applications/EA Games/The Sims 4.app") {
            // Retain the established journal/backup location for in-place upgrades.
            return home.appendingPathComponent("Library/Application Support/Sims4 Mac Modes").path
        }
        let hash = SHA256.hash(data: Data(installationKey(app).utf8)).map { String(format: "%02x", $0) }.joined()
        return URL(fileURLWithPath: app).deletingLastPathComponent()
            .appendingPathComponent(".Sims4MacModes-\(getuid())", isDirectory: true)
            .appendingPathComponent(hash, isDirectory: true).path
    }
    static func make(name: String, appPath: String, accountLabel: String = "") -> InstallationProfile {
        let app = normalize(appPath)
        return .init(id: UUID(), name: name, accountLabel: accountLabel, appPath: app,
                     packsPath: defaultPacks(for: app), statePath: defaultState(for: app))
    }
}

enum ProfileError: LocalizedError {
    case invalid(String, String)
    var errorDescription: String? { if case let .invalid(de, _) = self { return de }; return nil }
    @MainActor var displayMessage: String {
        if case let .invalid(de, en) = self { return L(de, en) }
        return ""
    }
}

struct InstallationProfiles: Codable, Sendable {
    var schema = 1
    var selectedID: UUID
    var profiles: [InstallationProfile]
    var selected: InstallationProfile? { profiles.first { $0.id == selectedID } }
    static var storageURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sims4 Mac Modes/installation-profiles.json")
    }
    static func initial(home: URL = FileManager.default.homeDirectoryForCurrentUser, defaultName: String = "Default") -> InstallationProfiles {
        let paths = ["/Applications/EA Games/The Sims 4.app", "/Applications/The Sims 4.app",
                     home.appendingPathComponent("Applications/EA Games/The Sims 4.app").path,
                     home.appendingPathComponent("Applications/The Sims 4.app").path]
        let found = paths.filter { FileManager.default.fileExists(atPath: $0) }
        let choices = found.isEmpty ? [paths[0]] : found
        let profiles = choices.enumerated().map { index, path in
            InstallationProfile.make(name: index == 0 ? defaultName : "Installation \(index + 1)", appPath: path)
        }
        return .init(selectedID: profiles[0].id, profiles: profiles)
    }
    static func load(from url: URL = storageURL, defaultName: String = "Default") throws -> InstallationProfiles {
        try rejectLinks(url)
        guard FileManager.default.fileExists(atPath: url.path) else { return initial(defaultName: defaultName) }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) <= 1_048_576 else {
            throw ProfileError.invalid("Die Profildatei ist ungültig oder zu groß.", "The profile file is invalid or too large.")
        }
        let store = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        try store.validate()
        return store
    }
    func validate() throws {
        guard schema == 1, !profiles.isEmpty, profiles.count <= 100,
              Set(profiles.map(\.id)).count == profiles.count, selected != nil else {
            throw ProfileError.invalid("Die Profilliste ist ungültig. Vorhandene Profile wurden nicht überschrieben.", "The profile list is invalid. Existing profiles have not been overwritten.")
        }
        var states: [String: String] = [:]
        var installations: [String: String] = [:]
        for profile in profiles {
            guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  profile.name.count <= 80, profile.accountLabel.count <= 160,
                  !profile.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !profile.accountLabel.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ProfileError.invalid("Verwende einen Profilnamen mit bis zu 80 Zeichen. Gespeicherte Profilangaben dürfen keine Steuerzeichen enthalten.", "Use a profile name of up to 80 characters. Stored profile details must not contain control characters.")
            }
            for path in [profile.appPath, profile.packsPath, profile.statePath] {
                guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      path == InstallationProfile.normalize(path) else {
                    throw ProfileError.invalid("Bitte gültige absolute Ordnerpfade verwenden.", "Use valid absolute folder paths.")
                }
            }
            guard profile.appPath.hasSuffix(".app") else {
                throw ProfileError.invalid("Wähle die Spiel-App mit der Endung .app.", "Choose the game application ending in .app.")
            }
            let app = InstallationProfile.installationKey(profile.appPath)
            let state = InstallationProfile.installationKey(profile.statePath)
            guard (try? SimsLocalDisplayName.normalized(profile.localDisplayName)) == profile.localDisplayName else {
                throw ProfileError.invalid("Bitte einen gültigen lokalen Spielnamen mit 1–40 Zeichen eingeben.", "Enter a valid local display name with 1–40 characters.")
            }
            guard !state.hasPrefix(app + "/"), !app.hasPrefix(state + "/"), state != app else {
                throw ProfileError.invalid("Spiel-App und Sicherungsordner müssen getrennt liegen.", "The game application and backup folder must be separate.")
            }
            if let previous = states[app], previous != state {
                throw ProfileError.invalid("Profile derselben Installation müssen denselben Sicherungsordner nutzen.", "Profiles for the same installation must share its backup folder.")
            }
            if let previous = installations[state], previous != app {
                throw ProfileError.invalid("Jede Spielinstallation braucht einen eigenen Sicherungsordner.", "Each game installation needs its own backup folder.")
            }
            states[app] = state
            installations[state] = app
        }
    }
    func save(to url: URL = storageURL) throws {
        try validate()
        try Self.rejectLinks(url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private static func rejectLinks(_ url: URL) throws {
        var current = url
        while current.path != "/" {
            if (try? FileManager.default.attributesOfItem(atPath: current.path)[.type]) as? FileAttributeType == .typeSymbolicLink {
                throw ProfileError.invalid("Die Profildatei darf nicht über eine Verknüpfung gespeichert werden.", "The profile file must not be stored through a symbolic link.")
            }
            current.deleteLastPathComponent()
        }
    }
}

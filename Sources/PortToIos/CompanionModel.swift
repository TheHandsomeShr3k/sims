import AppKit
import Foundation
import Observation
import PortCore

@MainActor @Observable final class CompanionModel {
    static let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/sims-companion")
    var preferences = CompanionPreferences()
    var savedPreferences = CompanionPreferences()
    var preferencesReady = true
    var savePath: String
    var snapshots: [SaveSnapshot] = []
    var localRecords: [SaveRecord] = []
    var remoteRecords: [SaveRecord] = []
    var selectedSlots: Set<String> = []
    var devices: [CompanionDevice] = []
    var deviceID = ""
    var runtime: String?
    var receipt: DeviceReceipt?
    var artifacts: [DisposableArtifact] = []
    var selectedArtifacts: Set<UUID> = []
    var freeBytes: Int64?
    var status = ""
    var error: String?
    private(set) var busy = false
    private(set) var progress: Double?
    private(set) var comparedDeviceID: String?
    @ObservationIgnored var externalBusy: () -> Bool = { false }
    @ObservationIgnored var protectedPaths: () -> [URL] = { [] }
    @ObservationIgnored private var remoteFolder: URL?
    @ObservationIgnored private let client = CompanionDeviceClient()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var registered: [DisposableArtifact] = []
    var savesURL: URL { URL(fileURLWithPath: savePath).standardizedFileURL }
    var backupRoot: URL { Self.root.appendingPathComponent("Backups") }
    var canWork: Bool { !busy && !externalBusy() }
    var preferencesDirty: Bool { preferences != savedPreferences }
    var slotNames: [String] { Set((localRecords + remoteRecords).filter(\.isSlot).map(\.path)).sorted() }
    var canTransfer: Bool { canWork && !selectedSlots.isEmpty && comparedDeviceID == deviceID }
    var lastTransfer: String { UserDefaults.standard.string(forKey: "sims.transfer." + deviceID) ?? L("Noch keine Übertragung", "No transfer yet") }
    var pendingTransfer: String? { UserDefaults.standard.string(forKey: "sims.transfer.pending." + deviceID) }
    var canConfigureDevice: Bool { runtime.map { $0.compare("1.38", options: .numeric) != .orderedAscending } ?? false }

    init() {
        savePath = UserDefaults.standard.string(forKey: "sims.savesPath") ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Electronic Arts/The Sims 4/saves").path
        let url = Self.root.appendingPathComponent("preferences.json")
        if FileManager.default.fileExists(atPath: url.path) {
            do { preferences = try JSONDecoder().decode(CompanionPreferences.self, from: Data(contentsOf: url)); try preferences.validate() }
            catch { self.error = error.localizedDescription; preferencesReady = false }
        }
        savedPreferences = preferences
        registered = (try? JSONDecoder().decode([DisposableArtifact].self, from: Data(contentsOf: Self.root.appendingPathComponent("artifacts.json")))) ?? []
    }
    func run(_ title: String, _ action: @escaping @MainActor () async throws -> Void) {
        guard canWork else { return }
        busy = true; error = nil; status = title; progress = nil
        task = Task {
            defer { busy = false; progress = nil }
            do { try await action() }
            catch is CancellationError { status = L("Abgebrochen; Spielstände bleiben erhalten.", "Cancelled; saves are preserved.") }
            catch { self.error = error.localizedDescription; status = L("Vorgang nicht abgeschlossen", "Operation not completed") }
        }
    }
    func requireMacStopped() throws {
        guard savesURL.lastPathComponent.lowercased() == "saves", !savesURL.path.hasPrefix(Self.root.path + "/") else {
            throw PortError.invalid(L("Bitte den Spielstandordner „saves“ der Mac-Installation auswählen.", "Choose the Mac installation's saves folder."))
        }
        if NSWorkspace.shared.runningApplications.contains(where: { app in
            let path = app.executableURL?.path.lowercased() ?? ""
            return path.contains("the sims 4.app/") || path.contains("thesims4.app/")
        }) { throw PortError.invalid(L("Bitte Die Sims 4 auf dem Mac schließen.", "Please close The Sims 4 on the Mac.")) }
    }
    func automaticBackup(reason: String) async throws {
        try requireMacStopped()
        let source = savesURL, store = backupRoot
        let snapshot = try await Task.detached { try SaveLibrary.backup(source, in: store, reason: reason) }.value
        snapshots.insert(snapshot, at: 0)
    }
    func chooseSaves() {
        guard canWork else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.message = L("Den Ordner „saves“ der gewünschten Sims-Installation auswählen.", "Choose the saves folder for the Sims installation.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        savePath = url.resolvingSymlinksInPath().path
        UserDefaults.standard.set(savePath, forKey: "sims.savesPath")
        localRecords = []; remoteRecords = []; selectedSlots = []; comparedDeviceID = nil
        refreshSaves()
    }
    func refreshSaves() {
        run(L("Spielstände werden gelesen …", "Reading saves…")) {
            let source = self.savesURL, backups = self.backupRoot
            let values = try await Task.detached { (try SaveLibrary.inventory(source), try SaveLibrary.snapshots(in: backups)) }.value
            self.localRecords = values.0; self.snapshots = values.1
            self.status = L("Spielstände und Sicherungen aktualisiert.", "Saves and backups refreshed.")
        }
    }
    func backupNow() {
        run(L("Spielstände werden gesichert …", "Backing up saves…")) {
            try await self.automaticBackup(reason: "Manuell / manual")
            self.status = L("Sicherung geprüft und gespeichert.", "Backup verified and saved.")
        }
    }
    func restore(_ snapshot: SaveSnapshot) {
        run(L("Sicherung wird wiederhergestellt …", "Restoring backup…")) {
            try self.requireMacStopped()
            let target = self.savesURL, backups = self.backupRoot
            let source = backups.appendingPathComponent(snapshot.id.uuidString + "/saves")
            try await Task.detached {
                try SaveLibrary.restore(from: source, records: snapshot.records, to: target, backups: backups, expected: SaveLibrary.inventory(target))
            }.value
            self.localRecords = try SaveLibrary.inventory(target); self.snapshots = try SaveLibrary.snapshots(in: backups)
            self.status = L("Wiederhergestellt. Der vorherige Stand ist gesichert.", "Restored. The previous saves are backed up.")
        }
    }
    func refreshDevices() {
        run(L("Geräte werden geprüft …", "Checking devices…")) {
            self.devices = try await self.client.devices()
            if !self.devices.contains(where: { $0.id == self.deviceID && $0.connected }) { self.deviceID = self.devices.first(where: \.connected)?.id ?? "" }
            try await self.inspectDevice()
            self.status = L("Geräteübersicht aktualisiert.", "Device overview refreshed.")
        }
    }
    func selectDevice() {
        runtime = nil; receipt = nil; comparedDeviceID = nil; selectedSlots = []; remoteRecords = []
        guard !deviceID.isEmpty else { return }
        run(L("Gerät wird gelesen …", "Reading device…")) { try await self.inspectDevice(); self.status = L("Gerät gelesen.", "Device read.") }
    }
    private func inspectDevice() async throws {
        runtime = nil; receipt = nil
        guard !deviceID.isEmpty else { return }
        runtime = try await client.runtime(device: deviceID)
        guard runtime != nil else { return }
        let folder = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let list = try await client.files(device: deviceID, path: "Documents")
        if list.contains(where: { String(describing: $0).contains("BobaDevice.json") }) {
            let file = folder.appendingPathComponent("receipt.json")
            try await client.copy(device: deviceID, from: "Documents/BobaDevice.json", to: file.path, upload: false)
            receipt = try JSONDecoder().decode(DeviceReceipt.self, from: Data(contentsOf: file))
            if let receipt, receipt.outcome == "applied", let id = receipt.transferID {
                UserDefaults.standard.set(L("Übernommen: ", "Applied: ") + Date(timeIntervalSince1970: receipt.transferDate ?? receipt.date).formatted() + " · " + id.prefix(8), forKey: "sims.transfer." + deviceID)
                if UserDefaults.standard.string(forKey: "sims.transfer.pendingID." + deviceID) == id {
                    UserDefaults.standard.removeObject(forKey: "sims.transfer.pending." + deviceID)
                    UserDefaults.standard.removeObject(forKey: "sims.transfer.pendingID." + deviceID)
                }
            }
        }
    }
    func compare() {
        run(L("Spielstände werden verglichen …", "Comparing saves…")) {
            guard !self.deviceID.isEmpty else { throw PortError.invalid("Bitte ein verbundenes Gerät wählen.") }
            try self.requireMacStopped()
            let folder = try self.makeWorkspace()
            do {
                self.remoteRecords = try await self.client.downloadSaves(device: self.deviceID, to: folder.appendingPathComponent("saves"))
                let source = self.savesURL
                self.localRecords = try await Task.detached { try SaveLibrary.inventory(source) }.value
                if let old = self.remoteFolder { try? FileManager.default.removeItem(at: old.deletingLastPathComponent()) }
                self.remoteFolder = folder.appendingPathComponent("saves")
                self.comparedDeviceID = self.deviceID; self.selectedSlots = []
                self.status = L("Vorschau bereit. Spielstände und Richtung auswählen.", "Preview ready. Select saves and a direction.")
            } catch { try? FileManager.default.removeItem(at: folder); throw error }
        }
    }
    func comparison(_ path: String) -> String {
        let a = localRecords.first { $0.path == path }, b = remoteRecords.first { $0.path == path }
        guard let a else { return L("Nur auf Gerät", "Device only") }; guard let b else { return L("Nur auf Mac", "Mac only") }
        if a.sha256 == b.sha256 { return L("Identisch", "Identical") }
        if abs(a.modified - b.modified) < 1 { return L("Konflikt · gleicher Zeitpunkt", "Conflict · same timestamp") }
        return a.modified > b.modified ? L("Mac neuer", "Mac newer") : L("Gerät neuer", "Device newer")
    }
    func transfer(toDevice: Bool) {
        guard canTransfer else { return }
        let slots = selectedSlots, device = deviceID
        run(L("Übertragung wird vorbereitet …", "Preparing transfer…")) {
            try self.requireMacStopped()
            guard let remoteFolder = self.remoteFolder else { throw PortError.invalid("Bitte zuerst vergleichen.") }
            let sourceRecords = toDevice ? self.localRecords : self.remoteRecords
            guard slots.allSatisfy({ name in sourceRecords.contains { $0.path == name } }) else { throw PortError.invalid("Ein ausgewählter Spielstand fehlt auf der Quellseite.") }
            let records = sourceRecords.filter { record in slots.contains(where: { record.path == $0 || record.path.hasPrefix($0 + ".ver") }) }
            let folder = try self.makeWorkspace()
            defer { try? FileManager.default.removeItem(at: folder) }
            let currentRemote = try await self.client.downloadSaves(device: device, to: folder.appendingPathComponent("current"))
            guard SaveLibrary.sameContent(currentRemote, self.remoteRecords), SaveLibrary.sameContent(self.localRecords, try SaveLibrary.inventory(self.savesURL)) else { throw PortError.invalid("Spielstände geändert. Bitte erneut vergleichen.") }
            self.progress = 0.3
            if toDevice {
                guard self.canConfigureDevice else { throw PortError.invalid("Für sichere Übertragungen wird Laufzeit 1.38 benötigt.") }
                let store = self.backupRoot, remote = folder.appendingPathComponent("current")
                _ = try await Task.detached { try SaveLibrary.backup(remote, in: store, reason: "Gerät vor Übertragung / device before transfer") }.value
                let transfer = SaveTransfer(expected: self.remoteRecords, incoming: records)
                try await self.client.stageTransfer(device: device, source: self.savesURL, transfer: transfer, workspace: folder)
                self.status = L("Geprüft übertragen. Wird beim nächsten Spielstart übernommen; danach Geräteübersicht aktualisieren.", "Uploaded and verified. Applied at the next game launch; refresh the device overview afterwards.")
                UserDefaults.standard.set(transfer.id, forKey: "sims.transfer.pendingID." + device)
                UserDefaults.standard.set(L("Vorbereitet: ", "Staged: ") + Date().formatted() + " · " + transfer.id.prefix(8), forKey: "sims.transfer.pending." + device)
            } else {
                let merged = folder.appendingPathComponent("merged"), local = self.savesURL, backups = self.backupRoot, expected = self.localRecords
                try await Task.detached {
                    try SaveLibrary.copy(expected, from: local, to: merged)
                    try SaveLibrary.copy(records, from: remoteFolder, to: merged)
                    try SaveLibrary.restore(from: merged, records: SaveLibrary.inventory(merged), to: local, backups: backups, expected: expected)
                }.value
                self.status = L("Spielstände auf dem Mac übernommen und vorheriger Stand gesichert.", "Saves transferred to the Mac; previous saves backed up.")
                UserDefaults.standard.set(Date().formatted() + " · Gerät → Mac", forKey: "sims.transfer." + device)
            }
            self.comparedDeviceID = nil; self.selectedSlots = []; self.progress = 1
            self.snapshots = try SaveLibrary.snapshots(in: self.backupRoot)
        }
    }
    func savePreferences(resetDisplay: Bool = false, resetTouch: Bool = false) {
        guard canWork else { return }
        if resetDisplay { preferences.phoneSize = 0; preferences.padSize = 0 }
        if resetTouch { preferences.sensitivity = 1; preferences.zoom = 1; preferences.rotation = 1; preferences.rightClick = true; preferences.holdSeconds = 0.6 }
        do {
            if resetDisplay || preferences.phoneSize != savedPreferences.phoneSize || preferences.padSize != savedPreferences.padSize {
                preferences.displayRevision = UUID().uuidString
            }
            preferences.revision = UUID().uuidString
            try SaveLibrary.safeDirectory(Self.root, create: true)
            try preferences.data().write(to: Self.root.appendingPathComponent("preferences.json"), options: .atomic)
            savedPreferences = preferences; preferencesReady = true; error = nil
            status = L("Gespeichert für neue Exporte. Auf dem verbundenen Gerät separat anwenden.", "Saved for new exports. Apply separately to the connected device.")
        } catch { self.error = error.localizedDescription }
    }
    func sendPreferences() {
        guard !preferencesDirty, preferencesReady else { return }
        run(L("Einstellungen werden übertragen …", "Sending settings…")) {
            guard self.canConfigureDevice else { throw PortError.invalid("Laufzeit 1.38 oder neuer erforderlich.") }
            try await self.client.requireStopped(device: self.deviceID)
            let folder = try self.makeWorkspace(); defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("settings.json")
            try self.savedPreferences.data().write(to: file)
            try await self.client.copy(device: self.deviceID, from: file.path, to: "Documents/BobaSettings.json", upload: true)
            self.status = L("Einstellungen übertragen. Wirksam beim nächsten Spielstart.", "Settings sent. Effective at the next game launch.")
        }
    }
    func registerExport(_ url: URL) {
        do {
            let item = try CompanionStorage.artifact(url, kind: "Export")
            registered.removeAll { $0.path == url.path }; registered.append(item)
            try persistArtifacts()
        } catch { self.error = error.localizedDescription }
    }
    func addOldExport() {
        guard canWork else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.zip, .init(filenameExtension: "ipa") ?? .zip]; panel.allowsMultipleSelection = true
        panel.message = L("Alte Sims-Exporte zur Speicherverwaltung hinzufügen. Es wird noch nichts gelöscht.", "Add old Sims exports to storage management. Nothing is deleted yet.")
        if panel.runModal() == .OK { for url in panel.urls { registerExport(url) }; scanStorage() }
    }
    private func persistArtifacts() throws {
        try SaveLibrary.safeDirectory(Self.root, create: true)
        try JSONEncoder().encode(registered).write(to: Self.root.appendingPathComponent("artifacts.json"), options: .atomic)
    }
    func scanStorage() {
        run(L("Speicher wird geprüft …", "Checking storage…")) {
            let registered = self.registered, backups = self.backupRoot
            let temporary = Self.root.appendingPathComponent("Temporary")
            let activeTemporary = self.remoteFolder?.deletingLastPathComponent().path
            let updates = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/sims/Updates")
            let protected = self.protectedPaths()
            let result = try await Task.detached {
                var artifacts: [DisposableArtifact] = []
                for item in registered where FileManager.default.fileExists(atPath: item.path) {
                    let fresh = try CompanionStorage.artifact(URL(fileURLWithPath: item.path), kind: item.kind)
                    if fresh.inode == item.inode && fresh.modified == item.modified { artifacts.append(fresh) }
                }
                let snapshots = try SaveLibrary.snapshots(in: backups)
                for snapshot in snapshots.dropFirst() {
                    artifacts.append(try CompanionStorage.artifact(backups.appendingPathComponent(snapshot.id.uuidString), kind: "Sicherung / Backup · " + snapshot.date.formatted()))
                }
                for root in [temporary, updates] where FileManager.default.fileExists(atPath: root.path) {
                    try SaveLibrary.safeDirectory(root)
                    for folder in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                        guard folder.path != activeTemporary,
                              !protected.contains(where: { $0.path == folder.path || $0.path.hasPrefix(folder.path + "/") }),
                              root == temporary ? UUID(uuidString: folder.lastPathComponent) != nil : folder.lastPathComponent.hasPrefix("release-") else { continue }
                        artifacts.append(try CompanionStorage.artifact(folder, kind: root == temporary ? "Temporäre Übertragung / Temporary transfer" : "Alter Update-Build / Old update build"))
                    }
                }
                return (artifacts, try CompanionStorage.available(at: FileManager.default.homeDirectoryForCurrentUser))
            }.value
            self.artifacts = result.0; self.freeBytes = result.1; self.selectedArtifacts = []
            self.status = L("Nur registrierte Exporte und ältere Sicherungen werden angeboten. Die neueste Sicherung bleibt geschützt.", "Only registered exports and older backups are offered. The newest backup remains protected.")
        }
    }
    func cleanup() {
        let items = artifacts.filter { selectedArtifacts.contains($0.id) }
        guard !items.isEmpty else { return }
        run(L("Auswahl wird gelöscht …", "Deleting selection…")) {
            let newest = try SaveLibrary.snapshots(in: self.backupRoot).first.map { self.backupRoot.appendingPathComponent($0.id.uuidString) }
            let protected = self.protectedPaths() + [self.savesURL, Bundle.main.bundleURL] + [newest].compactMap { $0 }
            let receipt = try await Task.detached {
                try CompanionStorage.remove(items, protected: protected, volume: FileManager.default.homeDirectoryForCurrentUser)
            }.value
            let deleted = Set(items.map(\.path)); self.registered.removeAll { deleted.contains($0.path) }; try self.persistArtifacts()
            self.artifacts.removeAll { deleted.contains($0.path) }; self.selectedArtifacts = []; self.freeBytes = receipt.freeBytesAfter
            self.status = L("Gelöschte belegte Bytes: ", "Removed allocated bytes: ") + Self.bytes(receipt.allocatedBytesRemoved) + L(". Freier Speicher verändert um ", ". Available space changed by ") + Self.bytes(receipt.freeBytesAfter - receipt.freeBytesBefore) + L(" (APFS und andere Prozesse können den Messwert beeinflussen).", " (APFS and other processes can affect the measurement).")
        }
    }
    private func makeWorkspace() throws -> URL {
        let folder = Self.root.appendingPathComponent("Temporary/" + UUID().uuidString)
        try SaveLibrary.safeDirectory(folder, create: true); return folder
    }
    static func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
}

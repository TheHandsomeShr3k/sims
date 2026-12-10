import AppKit
import Foundation
import Observation
import PortCore

enum MacGameMode: String, CaseIterable, Identifiable, Sendable {
    case offlineLocal = "offline-local"
    case onlineOriginal = "online-original"
    case onlineLocal = "online-local"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .offlineLocal: "leaf"
        case .onlineOriginal: "globe"
        case .onlineLocal: "shippingbox"
        }
    }
    @MainActor var title: String {
        switch self {
        case .offlineLocal: L("Offline · lokale Packs", "Offline · local packs")
        case .onlineOriginal: L("Online · EA-Original", "Online · EA original")
        case .onlineLocal: L("Online · lokale Packs", "Online · local packs")
        }
    }
    @MainActor var detail: String {
        switch self {
        case .offlineLocal: L("Mit deinen vorbereiteten lokalen Inhalten offline spielen.", "Play offline with your prepared local content.")
        case .onlineOriginal: L("Die gesicherte Originalinstallation mit der normalen EA-Anbindung verwenden.", "Use the backed-up original installation with its standard EA connection.")
        case .onlineLocal: L("Lokale Packs mit EA-Anbindung. EA-Anmeldung und Galerie sind noch nicht im Spiel geprüft.", "Local packs with the EA connection. EA sign-in and Gallery have not yet been verified in game.")
        }
    }
}

@MainActor @Observable
final class MacModesModel {
    var selectedMode: MacGameMode = .offlineLocal
    var localDisplayNameDraft = SimsLocalDisplayName.defaultValue
    private(set) var isBusy = false
    private(set) var hasStatus = false
    private(set) var operationFailed = false
    private(set) var profileStore: InstallationProfiles?
    private(set) var snapshot: [String: Any] = [:]
    var editorProfile: InstallationProfile?
    private(set) var profileError: String?
    private(set) var diagnostic = ""
    private(set) var progressFraction: Double?
    private(set) var progressMessage = ""
    private(set) var originalBackupURL: URL?
    private var outcomeDE = "Bereit für die Statusprüfung."
    private var outcomeEN = "Ready to check the installation."

    @ObservationIgnored var beforeMutation: ((String) async throws -> Void)?
    @ObservationIgnored private var catalogueRepairPending = false
    var canRepairCatalogue: Bool { currentModeID == MacGameMode.offlineLocal.rawValue && gate.canPrepare(MacGameMode.offlineLocal.rawValue) && !hasUnsavedDisplayName }
    func repairCatalogue() {
        guard canRepairCatalogue else { return }
        selectedMode = .offlineLocal
        catalogueRepairPending = true
        prepareSelected()
    }
    @ObservationIgnored var onProfileChanged: ((URL, URL) -> Void)?
    @ObservationIgnored var onInstallationChanged: ((URL, URL) -> Void)?
    @ObservationIgnored var externalOperationIsActive: () -> Bool = { false }
    @ObservationIgnored private var didStart = false
    @ObservationIgnored private var operationTask: Task<Void, Never>?
    @ObservationIgnored private var notifyProfileAfterStatus = false
    @ObservationIgnored private var notifyInstallationAfterStatus = false
    @ObservationIgnored private var activeOperation: UUID?
    @ObservationIgnored private let profileStorageURL: URL
    @ObservationIgnored private let controllerOverride: URL?

    init(controllerURL: URL? = nil, profileStorageURL: URL = InstallationProfiles.storageURL) {
        self.controllerOverride = controllerURL
        self.profileStorageURL = profileStorageURL
    }

    var selectedProfile: InstallationProfile? { profileStore?.selected }
    var selectedMacAppURL: URL { URL(fileURLWithPath: selectedProfile?.appPath ?? "/Applications/EA Games/The Sims 4.app") }
    var selectedPacksURL: URL { URL(fileURLWithPath: selectedProfile?.packsPath ?? InstallationProfile.defaultPacks(for: selectedMacAppURL.path)) }
    var profiles: [InstallationProfile] { profileStore?.profiles ?? [] }
    var currentProfileName: String { selectedProfile?.name ?? L("Kein Profil", "No profile") }
    var localDisplayName: String { selectedProfile?.localDisplayName ?? SimsLocalDisplayName.defaultValue }
    var hasUnsavedDisplayName: Bool { localDisplayNameDraft != localDisplayName }
    var isValidDisplayNameDraft: Bool { (try? SimsLocalDisplayName.normalized(localDisplayNameDraft)) != nil }
    var supportsMacLocalDisplayName: Bool { supportedVersion == "1.130.60.1230" }
    var activeLocalDisplayName: String? { snapshot["active_display_name"] as? String }
    var preparedLocalDisplayName: String? { (snapshot["prepared_display_names"] as? [String: String])?[MacGameMode.offlineLocal.rawValue] }
    var blocksQuit: Bool { isBusy }
    var outcome: String { L(outcomeDE, outcomeEN) }
    var displayedProgress: String { LT(progressMessage) }
    var statusShort: String {
        if isBusy { return L("Vorgang läuft", "Working") }
        if !hasStatus { return L("Nicht geprüft", "Not checked") }
        if hasUnmanagedLocalMode { return L("Originalsicherung fehlt", "Original backup missing") }
        if !blockingReasons.isEmpty { return L("Wechsel gesperrt", "Switch unavailable") }
        return gate.supported ? L("Bereit", "Ready") : L("Nicht unterstützt", "Unsupported")
    }
    var currentModeText: String {
        guard hasStatus else { return L("Noch nicht geprüft", "Not checked yet") }
        return MacGameMode(rawValue: macControllerText(snapshot["current_mode"]))?.title ?? L("Unbekannt", "Unknown")
    }
    var currentModeID: String? { hasStatus ? snapshot["current_mode"] as? String : nil }
    var supportedVersion: String { macControllerText(snapshot["version"]).isEmpty ? "—" : macControllerText(snapshot["version"]) }
    var backupPath: String { macControllerText(snapshot["backup_path"]) }
    var blockingReasons: [String] { gate.blockers.map(LT) }
    var preflightErrors: [String] { (snapshot["preflight_errors"] as? [String] ?? []).map(LT) }
    var canEditProfiles: Bool { !isBusy && !externalOperationIsActive() && profileStore != nil }
    var canRefresh: Bool { !isBusy && !externalOperationIsActive() && selectedProfile != nil && controllerURL != nil }
    var canPrepare: Bool { !hasUnsavedDisplayName && gate.canPrepare(selectedMode.rawValue) }
    var canApply: Bool {
        !hasUnsavedDisplayName && gate.canApply(selectedMode.rawValue) &&
            (selectedMode != .offlineLocal || !supportsMacLocalDisplayName || preparedLocalDisplayName == localDisplayName)
    }
    var canRestore: Bool { gate.canRestore }
    var canRecover: Bool { gate.canRecover }
    var hasUnmanagedLocalMode: Bool { hasStatus && snapshot["state_health"] as? String == "unmanaged-local" }
    var canAdoptOriginal: Bool { gate.canAdoptOriginal }
    var canImportSelectedOriginal: Bool { canAdoptOriginal && originalBackupURL != nil }
    var availableController: Bool { controllerURL != nil }
    var isExternallyBusy: Bool { externalOperationIsActive() }

    private var controllerURL: URL? {
        let candidate = controllerOverride ?? Bundle.main.resourceURL?.appendingPathComponent("MacModes/controller/sims4_modes")
        return candidate.flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }
    }
    private var gate: ControllerActionGate {
        .init(snapshot: snapshot, hasStatus: hasStatus,
              busy: isBusy || externalOperationIsActive() || selectedProfile == nil || controllerURL == nil)
    }

    func availabilityText(for mode: MacGameMode) -> String {
        guard hasStatus else { return L("Noch nicht geprüft", "Not checked yet") }
        if hasUnmanagedLocalMode && currentModeID == mode.rawValue { return L("Erkannter Modus", "Recognized mode") }
        guard gate.available(mode.rawValue) else { return L("Nicht verfügbar", "Unavailable") }
        if currentModeID == mode.rawValue {
            if mode == .offlineLocal && supportsMacLocalDisplayName,
               let activeLocalDisplayName, activeLocalDisplayName != localDisplayName {
                return L("Aktiv mit anderem Namen", "Active with another name")
            }
            return L("Aktiver Modus", "Active mode")
        }
        if mode == .offlineLocal && supportsMacLocalDisplayName && gate.prepared(mode.rawValue)
            && preparedLocalDisplayName != localDisplayName {
            return L("Für anderen Namen vorbereitet", "Prepared for another name")
        }
        return gate.prepared(mode.rawValue) ? L("Vorbereitet", "Prepared") : L("Vorbereitung nötig", "Preparation needed")
    }

    func start() {
        guard !didStart else { return }
        didStart = true
        isBusy = true
        let storage = profileStorageURL
        let defaultName = L("Standard", "Default")
        operationTask = Task { [weak self] in
            do {
                let store = try await Task.detached(priority: .userInitiated) {
                    try InstallationProfiles.load(from: storage, defaultName: defaultName)
                }.value
                guard let self else { return }
                self.profileStore = store
                self.localDisplayNameDraft = store.selected?.localDisplayName ?? SimsLocalDisplayName.defaultValue
                self.isBusy = false
                self.notifyProfileAfterStatus = true
                self.refreshStatus()
                if !self.isBusy { self.deliverProfileChange() }
            } catch {
                guard let self else { return }
                self.isBusy = false
                self.operationFailed = true
                self.setOutcome("Profile konnten nicht geladen werden. Vorhandene Daten bleiben erhalten.", "Profiles could not be loaded. Existing data has been preserved.")
                self.diagnostic = self.message(for: error)
            }
        }
    }

    func refreshStatus() { run(["status"], de: "Installation wird geprüft …", en: "Checking the installation …") }
    func validateInstallation() { run(["validate"], de: "Installation wird geprüft …", en: "Validating the installation …") }
    func prepareSelected() {
        guard canPrepare else { return }
        var arguments = ["prepare", "--mode", selectedMode.rawValue]
        if selectedMode == .offlineLocal && supportsMacLocalDisplayName {
            arguments += ["--display-name", localDisplayName]
        }
        run(arguments, de: "Auswahl wird vorbereitet …", en: "Preparing the selected mode …")
    }
    func applySelected() {
        guard canApply else { return }
        var arguments = ["apply", "--mode", selectedMode.rawValue]
        if selectedMode == .offlineLocal && supportsMacLocalDisplayName {
            arguments += ["--display-name", localDisplayName]
        }
        run(arguments, de: "Modus wird angewendet …", en: "Applying the selected mode …")
    }
    func restoreOriginal() {
        guard canRestore else { return }
        run(["restore"], de: "Original wird wiederhergestellt …", en: "Restoring the original …")
    }
    func recoverInterruptedChange() {
        guard canRecover else { return }
        run(["recover"], de: "Unterbrochener Wechsel wird zurückgesetzt …", en: "Recovering the interrupted switch …")
    }
    func selectOriginalBackup(_ url: URL) {
        guard canAdoptOriginal, url.isFileURL, url.pathExtension.lowercased() == "app" else { return }
        originalBackupURL = url.standardizedFileURL
    }
    func adoptOriginalBackup() {
        guard canImportSelectedOriginal, let originalBackupURL else { return }
        run(["adopt-original", "--original-app", originalBackupURL.path],
            de: "Original-App wird geprüft und als Sicherung übernommen …",
            en: "Verifying and importing the original app as a backup …")
    }

    func selectProfile(_ id: UUID) {
        guard canEditProfiles, var store = profileStore, store.profiles.contains(where: { $0.id == id }), store.selectedID != id else { return }
        store.selectedID = id
        activateProfiles(store)
    }
    func beginNewProfile() {
        guard canEditProfiles, var profile = selectedProfile else { return }
        profile.id = UUID()
        profile.name = L("Neues Profil", "New profile")
        profile.accountLabel = ""
        profileError = nil
        editorProfile = profile
    }
    func beginEditProfile() {
        guard canEditProfiles, let profile = selectedProfile else { return }
        profileError = nil
        editorProfile = profile
    }
    func saveEditedProfile(_ profile: InstallationProfile) {
        guard canEditProfiles, var store = profileStore else { return }
        do {
            var profile = profile
            guard let normalized = try? SimsLocalDisplayName.normalized(profile.localDisplayName) else {
                throw ProfileError.invalid("Bitte einen gültigen lokalen Spielnamen mit 1–40 Zeichen eingeben.", "Enter a valid local display name with 1–40 characters.")
            }
            profile.localDisplayName = normalized
            if let index = store.profiles.firstIndex(where: { $0.id == profile.id }) {
                let previous = store.profiles[index]
                if InstallationProfile.installationKey(previous.appPath) != InstallationProfile.installationKey(profile.appPath)
                    || InstallationProfile.installationKey(previous.statePath) != InstallationProfile.installationKey(profile.statePath) {
                    let state = URL(fileURLWithPath: previous.statePath)
                    if ["state.json", "pending.json"].contains(where: { (try? FileManager.default.attributesOfItem(atPath: state.appendingPathComponent($0).path)) != nil }) {
                        throw ProfileError.invalid("Für diese Installation bestehen bereits Sicherungen oder eine Wiederherstellung. Lege für andere Installations- oder Sicherungspfade ein neues Profil an.", "This installation already has backups or recovery state. Create a new profile for a different installation or backup location.")
                    }
                }
                store.profiles[index] = profile
            } else { store.profiles.append(profile) }
            store.selectedID = profile.id
            try store.validate()
            activateProfiles(store)
        } catch { profileError = message(for: error) }
    }

    func saveLocalDisplayName(_ raw: String) {
        guard let selectedProfile else { return }
        var profile = selectedProfile
        profile.localDisplayName = raw
        saveEditedProfile(profile)
    }

    /// Port-source selection creates/selects a separate installation identity when needed.
    /// It never relocates an existing installation's original backup or recovery journal.
    func adoptSource(app: URL, packs: URL) {
        guard canEditProfiles, var store = profileStore else { return }
        let appPath = InstallationProfile.normalize(app.path)
        let packsPath = InstallationProfile.normalize(packs.path)
        guard selectedProfile?.appPath != appPath || selectedProfile?.packsPath != packsPath else { return }
        if let index = store.profiles.firstIndex(where: {
            InstallationProfile.installationKey($0.appPath) == InstallationProfile.installationKey(appPath)
                && $0.packsPath == packsPath
        }) {
            store.selectedID = store.profiles[index].id
        } else if let selected = store.selected,
                  InstallationProfile.installationKey(selected.appPath) == InstallationProfile.installationKey(appPath),
                  let index = store.profiles.firstIndex(where: { $0.id == selected.id }) {
            store.profiles[index].packsPath = packsPath
        } else {
            var profile = InstallationProfile.make(name: L("Installation", "Installation") + " \(store.profiles.count + 1)", appPath: appPath)
            profile.packsPath = packsPath
            if let sameApp = store.profiles.first(where: { InstallationProfile.installationKey($0.appPath) == InstallationProfile.installationKey(appPath) }) {
                profile.statePath = sameApp.statePath
                profile.localDisplayName = sameApp.localDisplayName
            }
            store.profiles.append(profile)
            store.selectedID = profile.id
        }
        activateProfiles(store)
    }

    private func activateProfiles(_ store: InstallationProfiles) {
        guard !isBusy && !externalOperationIsActive() else { return }
        isBusy = true
        profileError = nil
        let storage = profileStorageURL
        operationTask = Task { [weak self] in
            do {
                try await Task.detached(priority: .userInitiated) { try store.save(to: storage) }.value
                guard let self else { return }
                self.profileStore = store
                self.localDisplayNameDraft = store.selected?.localDisplayName ?? SimsLocalDisplayName.defaultValue
                self.snapshot = [:]
                self.hasStatus = false
                self.originalBackupURL = nil
                self.notifyInstallationAfterStatus = false
                self.isBusy = false
                self.editorProfile = nil
                self.notifyProfileAfterStatus = true
                self.refreshStatus()
                if !self.isBusy { self.deliverProfileChange() }
            } catch {
                guard let self else { return }
                self.isBusy = false
                self.profileError = self.message(for: error)
                self.operationFailed = true
                self.setOutcome("Profil wurde nicht gespeichert.", "The profile was not saved.")
            }
        }
    }

    private func deliverProfileChange() {
        guard notifyProfileAfterStatus, selectedProfile != nil else { return }
        notifyProfileAfterStatus = false
        onProfileChanged?(selectedMacAppURL, selectedPacksURL)
    }
    private func message(for error: Error) -> String {
        if let error = error as? ProfileError { return error.displayMessage }
        return error.localizedDescription
    }
    private func setOutcome(_ de: String, _ en: String) { outcomeDE = de; outcomeEN = en }

    private func run(_ arguments: [String], de: String, en: String, preserveOutcome: Bool = false) {
        guard !isBusy, !externalOperationIsActive(), let profile = selectedProfile, let command = arguments.first else { return }
        guard let controller = controllerURL else {
            operationFailed = true
            hasStatus = false
            setOutcome("Die mitgelieferte Mac-Laufzeit fehlt. Kopiere die vollständige App erneut.", "The bundled Mac runtime is missing. Copy the complete application again.")
            return
        }
        let id = UUID()
        activeOperation = id
        isBusy = true
        progressFraction = nil
        progressMessage = ""
        if !preserveOutcome { setOutcome(de, en); operationFailed = false; diagnostic = "" }
        operationTask = Task { [weak self] in
            guard let self else { return }
            if ["apply", "restore", "recover"].contains(command) {
                do { try await beforeMutation?("Vor Moduswechsel / before mode change") }
                catch {
                    isBusy = false; activeOperation = nil; operationFailed = true; catalogueRepairPending = false
                    setOutcome("Sicherung fehlgeschlagen. Der Wechsel wurde nicht ausgeführt.", "Backup failed. The mode was not changed.")
                    diagnostic = error.localizedDescription
                    return
                }
            }
            let execution = await MacModesControllerClient.execute(controller: controller, profile: profile, arguments: arguments) { [self] data in
                Task { @MainActor [weak self] in
                    guard let self, self.activeOperation == id, self.isBusy,
                          let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
                    self.progressMessage = String(macControllerText(event["message"] ?? event["phase"]).prefix(4096))
                    if let total = event["total"] as? Double, let completed = event["completed"] as? Double,
                       total.isFinite, completed.isFinite, total > 0 {
                        self.progressFraction = min(1, max(0, completed / total))
                    } else { self.progressFraction = nil }
                }
            }
            guard self.activeOperation == id else { return }
            self.finish(execution, command: command, preserveOutcome: preserveOutcome)
        }
    }

    private func finish(_ execution: MacControllerExecution, command: String, preserveOutcome: Bool) {
        isBusy = false
        activeOperation = nil
        progressFraction = nil
        progressMessage = ""
        let result = execution.finalData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let ok = ControllerResultPolicy.accepts(result, exitCode: execution.exitCode, malformed: execution.malformed, command: command)
        let data = ControllerResultPolicy.payload(result)
        let isStatus = command == "status" || command == "validate"
        if isStatus {
            hasStatus = ok
            snapshot = ok ? data : [:]
            if ok && !hasUnmanagedLocalMode { originalBackupURL = nil }
        }
        if !ok {
            operationFailed = true
            if ControllerResultPolicy.needsStatusRefreshAfterFailure(command) { hasStatus = false; snapshot = [:] }
            setOutcome("Der Vorgang konnte nicht abgeschlossen werden.", "The operation could not be completed.")
            diagnostic = execution.malformed ? L("Der Controller hat ungültige Daten geliefert. Prüfe den Status erneut.", "The controller returned invalid data. Check the status again.")
                : macControllerText(data["error"] ?? data["errors"] ?? data["message"])
            if diagnostic.isEmpty { diagnostic = execution.diagnostic.trimmingCharacters(in: .whitespacesAndNewlines) }
            if diagnostic.isEmpty { diagnostic = L("Kein gültiges Ergebnis erhalten.", "No valid result was received.") }
        } else if !preserveOutcome {
            operationFailed = false
            switch command {
            case "status": setOutcome("Status aktualisiert.", "Status updated.")
            case "validate": setOutcome("Prüfung abgeschlossen.", "Validation complete.")
            case "prepare": setOutcome("Auswahl vorbereitet. Du kannst sie jetzt ausdrücklich anwenden.", "The selected mode is prepared. You can now choose to apply it.")
            case "apply": setOutcome("Modus angewendet.", "Mode applied.")
            case "restore": setOutcome("Original wiederhergestellt.", "Original restored.")
            case "recover": setOutcome("Unterbrochener Wechsel zurückgesetzt.", "Interrupted switch recovered.")
            case "adopt-original":
                originalBackupURL = nil
                setOutcome("Originalsicherung geprüft und übernommen. Die Verwaltung ist wieder eingerichtet; der Spielmodus wurde nicht gewechselt.", "Original backup verified and imported. Management is set up again; the game mode has not changed.")
            default: setOutcome("Vorgang abgeschlossen.", "Operation complete.")
            }
        }
        if catalogueRepairPending && !ok { catalogueRepairPending = false }
        if catalogueRepairPending && isStatus && ok {
            catalogueRepairPending = false
            if canApply { applySelected(); return }
            operationFailed = true
            diagnostic = L("Katalog vorbereitet, aber die erneute Prüfung erlaubt keine Anwendung.", "Catalogue prepared, but revalidation does not permit applying it.")
        }
        // A failed mutation may leave a recoverable journal. Exactly one read-only
        // refresh follows; a failed refresh never retries itself or hides the failure.
        if ControllerResultPolicy.needsStatusRefreshAfterFailure(command) {
            // Even a refused/failed swap can have changed files before returning.
            // Invalidate the port inspection after its next trustworthy status.
            if command != "adopt-original" { notifyInstallationAfterStatus = true }
            run(["status"], de: "Status wird aktualisiert …", en: "Refreshing the status …", preserveOutcome: true)
        } else if isStatus {
            if ok && notifyInstallationAfterStatus {
                notifyInstallationAfterStatus = false
                onInstallationChanged?(selectedMacAppURL, selectedPacksURL)
            }
            deliverProfileChange()
        }
    }
}

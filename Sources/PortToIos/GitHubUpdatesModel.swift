import AppKit
import Foundation
import Darwin
import Observation
import PortCore

@MainActor @Observable
final class GitHubUpdatesModel {
    private static let defaultRepository = "TheHandsomeShr3k/sims"
    enum Phase: Equatable { case unconfigured, idle, checking, current, unavailable, available, incompatible, downloading, ready, failed }
    var repositoryInput: String
    private(set) var phase: Phase = .unconfigured
    private(set) var candidate: GitHubReleaseCandidate?
    private(set) var staged: GitHubStagedUpdate?
    private(set) var lastChecked: Date?
    private(set) var errorMessage: String?
    var automaticChecks: Bool { didSet { defaults.set(automaticChecks, forKey: "updates.checks") } }
    var automaticDownloads: Bool { didSet { defaults.set(automaticDownloads, forKey: "updates.downloads") } }
    var installOnQuit: Bool { didSet { defaults.set(installOnQuit, forKey: "updates.installOnQuit") } }
    var isBusy: Bool { phase == .checking || phase == .downloading || preparingSaveBackup }
    var blocksQuit: Bool { phase == .downloading || preparingSaveBackup }
    var isConfigured: Bool { repository != nil }
    var operationBusy: Bool { operationGuard?() ?? false }
    var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.4.3" }
    var currentBuild: Int { (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init) ?? 7 }
    var availableVersion: String? { staged?.manifest.version ?? candidate?.manifest.version }
    var repositoryLabel: String { repository?.canonical ?? L("Noch nicht verbunden", "Not connected yet") }
    var statusTitle: String {
        switch phase {
        case .unconfigured: L("GitHub noch nicht verbunden", "GitHub is not connected yet")
        case .idle: L("Bereit für die erste Prüfung", "Ready for the first check")
        case .checking: L("Stabile Version wird geprüft …", "Checking the stable release …")
        case .current: L("Du bist auf dem aktuellen Stand", "You are up to date")
        case .unavailable: L("Noch kein passendes Release", "No matching release yet")
        case .available: L("Ein Update ist verfügbar", "An update is available")
        case .incompatible: L("Neueres macOS erforderlich", "A newer macOS is required")
        case .downloading: L("Gesamte App wird geladen und geprüft …", "Downloading and verifying the whole app …")
        case .ready: L("Update ist bereit", "The update is ready")
        case .failed: L("Update konnte nicht abgeschlossen werden", "The update could not be completed")
        }
    }
    var statusDetail: String {
        switch phase {
        case .unconfigured: L("Die Update-Quelle ist getrennt. Verbinde ein öffentliches GitHub-Repository, um Updates zu erhalten.", "The update source is disconnected. Connect a public GitHub repository to receive updates.")
        case .idle: L("Die Quelle ist gespeichert. Prüfe jetzt die neueste stabile Gesamtversion.", "The source is saved. Check the latest stable whole-app release.")
        case .checking: L("Nur veröffentlichte stabile Releases aus deiner gewählten Quelle werden berücksichtigt.", "Only published stable releases from your selected source are considered.")
        case .current: L("Die gewählte Quelle bietet keine neuere kompatible Gesamtversion an.", "The selected source offers no newer compatible whole-app release.")
        case .unavailable: L("Das Repository ist nicht öffentlich erreichbar oder besitzt noch kein stabiles Release. Die installierte App bleibt erhalten.", "The repository is not publicly available or has no stable release yet. The installed app is kept.")
        case .available: L("App, integrierte Werkzeuge, Laufzeit, Profile und Fixes werden gemeinsam aktualisiert.", "The app, bundled tools, runtime, profiles and fixes are updated together.")
        case .incompatible: L("Dieses Release benötigt macOS \(candidate?.manifest.minimumMacOS ?? "—") oder neuer. Es wird nicht installiert.", "This release requires macOS \(candidate?.manifest.minimumMacOS ?? "—") or later. It will not be installed.")
        case .downloading: L("Dateiprüfsumme, Archivpfade, Apple-Silicon-App und Signatur werden geprüft. Die laufende App wird dabei nicht verändert.", "The checksum, archive paths, Apple Silicon app and signature are being verified. The running app is not changed.")
        case .ready: !installOnQuit ? L("Geprüftes Paket bereitgestellt. Mit „Neu starten & aktualisieren“ kannst du die Installation beginnen.", "The verified package is prepared. Choose “Restart and update” to begin installation.") : operationBusy ? L("Bereitgestellt. Die Installation wartet, bis Export und Mac-Vorgänge beendet sind und du die App neu startest.", "Prepared. Installation waits until exports and Mac operations finish and you restart the app.") : L("Beim nächsten Beenden wird die vollständige App ausgetauscht und neu geöffnet. Die bisherige Version bleibt als Sicherung erhalten.", "At the next quit, the whole app will be replaced and reopened. The previous version is kept as a backup.")
        case .failed: errorMessage ?? L("Bitte versuche es erneut.", "Please try again.")
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let service: GitHubUpdateService
    @ObservationIgnored private var repository: GitHubRepository?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var periodicTask: Task<Void, Never>?
    @ObservationIgnored private var operationGuard: (@MainActor () -> Bool)?
    @ObservationIgnored private var didStart = false
    @ObservationIgnored var beforeInstall: (() async throws -> Void)?
    private var preparingSaveBackup = false
    @ObservationIgnored private var saveBackupReady = false
    @ObservationIgnored private var installerStarted = false
    @ObservationIgnored private var installerProcess: Process?
    private struct SavedUpdate: Codable { let repository: String; let staged: GitHubStagedUpdate }
    private struct InstallResult: Decodable { let schema: Int; let status: String; let build: Int? }
    private var updatesDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "sims/Updates", directoryHint: .isDirectory)
    }
    init(defaults: UserDefaults = .standard, service: GitHubUpdateService = GitHubUpdateService()) {
        self.defaults = defaults; self.service = service
        let storedRepository = defaults.string(forKey: "updates.repository")
        let configured = storedRepository ?? Self.defaultRepository
        if storedRepository == nil {
            // Persist the initial source so later launches retain its check interval.
            defaults.set(configured, forKey: "updates.repository")
            defaults.removeObject(forKey: "updates.lastChecked")
        }
        let selected = try? GitHubRepository(configured)
        repositoryInput = selected?.webURL.absoluteString ?? configured
        repository = selected
        automaticChecks = defaults.object(forKey: "updates.checks") == nil ? true : defaults.bool(forKey: "updates.checks")
        automaticDownloads = defaults.object(forKey: "updates.downloads") == nil ? true : defaults.bool(forKey: "updates.downloads")
        installOnQuit = defaults.object(forKey: "updates.installOnQuit") == nil ? true : defaults.bool(forKey: "updates.installOnQuit")
        lastChecked = storedRepository == nil ? nil : defaults.object(forKey: "updates.lastChecked") as? Date
        phase = repository == nil ? .unconfigured : .idle
    }
    func configureOperationGuard(_ isBusy: @escaping @MainActor () -> Bool) { operationGuard = isBusy }
    func start() {
        guard !didStart else { return }; didStart = true
        restorePreparedUpdate()
        if automaticChecks, staged == nil { checkNow(automatic: true) }
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(86_400)) } catch { break }
                guard let self else { break }
                if self.automaticChecks, !self.isBusy, self.staged == nil { self.checkNow(automatic: true) }
            }
        }
    }
    func saveRepository() {
        guard !isBusy else { return }
        let text = repositoryInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            repository = nil; defaults.set("", forKey: "updates.repository"); candidate = nil; staged = nil
            defaults.removeObject(forKey: "updates.stagedDirectory"); defaults.removeObject(forKey: "updates.lastChecked")
            lastChecked = nil; phase = .unconfigured; errorMessage = nil; return
        }
        do {
            let selected = try GitHubRepository(text)
            if selected != repository { staged = nil; candidate = nil; defaults.removeObject(forKey: "updates.stagedDirectory"); defaults.removeObject(forKey: "updates.lastChecked"); lastChecked = nil }
            repository = selected; repositoryInput = selected.webURL.absoluteString
            defaults.set(selected.canonical, forKey: "updates.repository"); phase = .idle; errorMessage = nil
            checkNow(automatic: false)
        } catch { show(error) }
    }
    func checkNow(automatic: Bool = false) {
        guard !isBusy, staged == nil, let repository else { return }
        if automatic, let lastChecked, Date().timeIntervalSince(lastChecked) < 24 * 3600 { return }
        errorMessage = nil; phase = .checking
        let build = currentBuild, version = currentVersion
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await service.check(repository: repository, currentBuild: build, currentVersion: version, osVersion: osVersion)
                guard !Task.isCancelled else { return }
                lastChecked = Date(); defaults.set(lastChecked, forKey: "updates.lastChecked"); candidate = nil
                switch result {
                case .current: phase = .current
                case .unavailable: phase = .unavailable
                case .incompatible(let release): candidate = release; phase = .incompatible
                case .available(let release): candidate = release; phase = .available
                }
                task = nil
                if case .available = phase, automaticDownloads { downloadAvailable() }
            } catch { if Task.isCancelled { phase = .idle } else { show(error) }; task = nil }
        }
    }
    func downloadAvailable() {
        guard !isBusy, let candidate, phase == .available else { return }
        phase = .downloading; errorMessage = nil
        let root = updatesDirectory
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let prepared = try await service.stage(candidate, in: root)
                let receipt = SavedUpdate(repository: candidate.repository.canonical, staged: prepared)
                let data = try JSONEncoder().encode(receipt)
                let location = prepared.directory.appending(path: "ready.json")
                try data.write(to: location, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: location.path)
                staged = prepared; defaults.set(prepared.directory.path, forKey: "updates.stagedDirectory")
                phase = .ready; task = nil
            } catch { if Task.isCancelled { phase = .available } else { show(error) }; task = nil }
        }
    }
    func cancel() { task?.cancel() }
    func discardPreparedUpdate() {
        guard !isBusy, !installerStarted else { return }
        saveBackupReady = false
        staged = nil; defaults.removeObject(forKey: "updates.stagedDirectory")
        errorMessage = nil; phase = repository == nil ? .unconfigured : .idle
        checkNow()
    }
    func openRelease() { if let candidate { NSWorkspace.shared.open(candidate.releaseURL) } }
    func revealDownload() { if let staged { NSWorkspace.shared.activateFileViewerSelecting([staged.appURL]) } }
    func restartToInstall() {
        guard staged != nil, !isBusy, !operationBusy else { return }
        installOnQuit = true; NSApp.terminate(nil)
    }
    /// Call once from the app delegate after its export/Mac-operation quit guards.
    func prepareForQuit() -> Bool {
        guard !blocksQuit, !operationBusy else { return false }
        guard installOnQuit, let staged else { task?.cancel(); return true }
        if installerStarted { return true }
        if !saveBackupReady, let beforeInstall {
            preparingSaveBackup = true
            Task {
                do {
                    try await beforeInstall()
                    preparingSaveBackup = false; saveBackupReady = true
                    NSApp.terminate(nil)
                } catch { preparingSaveBackup = false; show(error) }
            }
            return false
        }
        do {
            let target = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
            guard target.pathExtension == "app", FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path) else { throw GitHubUpdateError.targetNotWritable }
            let helper = target.appending(path: "Contents/MacOS/SimsUpdateInstaller")
            guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw GitHubUpdateError.invalidBundle }
            let plan = GitHubInstallPlan(staged: staged, targetApp: target, currentBuild: currentBuild)
            let path = try GitHubUpdateInstaller.preparePlan(plan)
            let process = Process(); process.executableURL = helper
            process.arguments = ["--plan", path.path, "--parent-pid", String(ProcessInfo.processInfo.processIdentifier)]
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); installerProcess = process; installerStarted = true
            return true
        } catch { saveBackupReady = false; installOnQuit = false; show(error); return false }
    }
    private func restorePreparedUpdate() {
        guard let repository, let value = defaults.string(forKey: "updates.stagedDirectory") else { return }
        let folder = URL(fileURLWithPath: value).standardizedFileURL
        guard folder.deletingLastPathComponent().path == updatesDirectory.standardizedFileURL.path,
              folder.lastPathComponent.hasPrefix("release-") else { defaults.removeObject(forKey: "updates.stagedDirectory"); return }
        do {
            let file = folder.appending(path: "ready.json")
            let attrs = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink != true, (attrs.fileSize ?? 0) <= 16_777_216 else { throw GitHubUpdateError.storage }
            let saved = try JSONDecoder().decode(SavedUpdate.self, from: Data(contentsOf: file))
            guard saved.repository == repository.canonical, saved.staged.directory.standardizedFileURL.path == folder.path,
                  saved.staged.manifest.build > currentBuild else { defaults.removeObject(forKey: "updates.stagedDirectory"); return }
            try saved.staged.manifest.validate()
            staged = saved.staged; phase = .ready
            if let result = try readInstallResult(folder.appending(path: "result.json")) {
                installOnQuit = false; phase = .failed
                errorMessage = installResultMessage(result.status)
            }
        } catch { defaults.removeObject(forKey: "updates.stagedDirectory"); show(error) }
    }
    private func readInstallResult(_ url: URL) throws -> InstallResult? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 { if errno == ENOENT { return nil }; throw GitHubUpdateError.storage }
        defer { close(fd) }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_nlink == 1, attributes.st_uid == getuid(), attributes.st_size > 0, attributes.st_size <= 16_384 else { throw GitHubUpdateError.storage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes = try handle.read(upToCount: 16_385) ?? Data()
        guard bytes.count == attributes.st_size else { throw GitHubUpdateError.storage }
        let result = try JSONDecoder().decode(InstallResult.self, from: bytes)
        guard result.schema == 1 else { throw GitHubUpdateError.storage }
        return result
    }
    private func installResultMessage(_ status: String) -> String {
        switch status {
        case "parent-still-running", "busy": L("Die Installation hat gewartet, weil sims. noch geöffnet war. Beende weitere Instanzen und versuche den Neustart erneut.", "Installation waited because sims. was still open. Close other instances and try restarting again.")
        case "target-changed": L("Die installierte App wurde inzwischen verändert. Prüfe erneut auf Updates, bevor du fortfährst.", "The installed app changed in the meantime. Check for updates again before continuing.")
        case "target-not-writable": L("Der App-Ordner ist nicht beschreibbar. Verschiebe sims. in einen beschreibbaren Programme-Ordner und starte sie dort.", "The app folder is not writable. Move sims. to a writable Applications folder and launch it there.")
        case "signature-invalid", "integrity-failed": L("Die erneute Paketprüfung ist fehlgeschlagen. Lade das Update neu; es wird nicht automatisch installiert.", "Package revalidation failed. Download the update again; it will not be installed automatically.")
        case "rollback-required": L("Der automatische Wiederherstellungsschritt ist fehlgeschlagen. Die gesicherte App liegt im gleichen Ordner wie sims.; prüfe sie vor einem weiteren Versuch.", "Automatic recovery failed. The backup app is in the same folder as sims.; check it before trying again.")
        case "installed", "installed-relaunch-required": L("Das Update wurde installiert. Öffne die aktualisierte App am bisherigen Ort erneut.", "The update was installed. Reopen the updated app at its original location.")
        default: L("Die letzte Installation wurde nicht abgeschlossen. Die automatische Installation ist pausiert; du kannst das Paket neu laden oder den Neustart erneut versuchen.", "The last installation did not finish. Automatic installation is paused; download the package again or retry restarting.")
        }
    }
    private func show(_ error: Error) {
        phase = .failed
        if let error = error as? GitHubUpdateError {
            errorMessage = switch error {
            case .invalidRepository: L("Bitte ein öffentliches GitHub-Repository als https://github.com/owner/repo eingeben. Zugangsdaten gehören nicht in die Adresse.", "Enter a public GitHub repository as https://github.com/owner/repo. Do not include credentials in the address.")
            case .invalidManifest: L("Dem Release fehlt ein gültiges sims-update.json mit vollständigem App-Paket und Komponentenliste.", "The release lacks a valid sims-update.json describing the complete app package and components.")
            case .invalidRelease: L("Die Antwort ist kein unterstütztes stabiles GitHub-Release.", "The response is not a supported stable GitHub release.")
            case .incompatible: L("Dieses Update passt nicht zu diesem Mac.", "This update is not compatible with this Mac.")
            case .network(let status): L("GitHub konnte nicht antworten (HTTP \(status)). Bitte später erneut prüfen.", "GitHub could not respond (HTTP \(status)). Try again later.")
            case .rateLimited: L("GitHub begrenzt gerade die Anfragen. Bitte später erneut prüfen.", "GitHub is limiting requests. Try again later.")
            case .integrity: L("Die Prüfsumme stimmt nicht. Das Update wurde verworfen.", "The checksum does not match. The update was rejected.")
            case .unsafeArchive: L("Das Update-Archiv enthält unsichere oder nicht unterstützte Einträge.", "The update archive contains unsafe or unsupported entries.")
            case .invalidBundle: L("Das Paket ist keine vollständige passende Apple-Silicon-App.", "The package is not a complete matching Apple Silicon app.")
            case .signature: L("Die App-Signatur konnte nicht bestätigt werden. Es wird nichts installiert.", "The app signature could not be verified. Nothing will be installed.")
            case .storage: L("Das Update konnte nicht sicher gespeichert oder gelesen werden.", "The update could not be safely stored or read.")
            case .downloadTooLarge: L("Das Paket überschreitet die Größenbegrenzung für App-Updates.", "The package exceeds the size limit for app updates.")
            case .targetNotWritable: L("Die aktuelle App liegt an einem schreibgeschützten Ort. Verschiebe sie in einen beschreibbaren Programme-Ordner und starte sie dort.", "The current app is in a read-only location. Move it to a writable Applications folder and launch it there.")
            }
        } else if (error as NSError).domain == NSURLErrorDomain {
            errorMessage = L("Die Verbindung zu GitHub ist fehlgeschlagen. Prüfe die Internetverbindung und versuche es erneut.", "The connection to GitHub failed. Check your internet connection and try again.")
        } else { errorMessage = L("Das Update konnte nicht sicher abgeschlossen werden. Die bisherige App bleibt erhalten.", "The update could not be completed safely. The existing app is kept.") }
    }
}

import AppKit
import CryptoKit
import Observation
import PortCore
import SwiftUI
import UniformTypeIdentifiers

enum WorkspacePage: String, CaseIterable, Identifiable {
    case project = "Projekt", packs = "Inhalte", fixes = "Port-Fixes", export = "Export"
    case macModes = "Spielmodus", installation = "Installation", updates = "Updates", profiles = "Profile"
    case saves = "Spielstände", devices = "Geräte", controls = "Bildschirm & Touch", storage = "Speicher", repair = "Reparatur"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .project: "square.stack.3d.up"
        case .packs: "shippingbox"
        case .fixes: "wrench.and.screwdriver"
        case .export: "arrow.up.doc"
        case .macModes: "desktopcomputer"
        case .installation: "internaldrive"
        case .updates: "arrow.triangle.2.circlepath"
        case .profiles: "person.crop.circle"
        case .saves: "externaldrive.badge.timemachine"
        case .devices: "ipad.and.iphone"
        case .controls: "hand.draw"
        case .storage: "internaldrive"
        case .repair: "wrench.and.screwdriver"
        }
    }
}

struct FixProfile: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let description: String
    let version: String
}

@MainActor @Observable
final class AppModel {
    var selection: WorkspacePage = .project
    var source: AppInspection?
    var sourceURL: URL?
    var packs: [PackEntry] = []
    var packsURL: URL?
    var isBusy = false
    var isCancelling = false
    var isPlanning = false
    var status = "Bereit für dein Projekt"
    var activity: [String] = []
    var exportCompletedBytes: Int64?
    var exportTotalBytes: Int64?
    var exportDetail: String?
    var lastExport: URL?
    var errorMessage: String?
    var exportFormat = "zip"
    var contentMode: SimsContentMode = .filesApp
    var showFileGuide = false
    var hasInspectedPacks = false
    var detectedFixVersion: String?
    var runtimeProfile: SimsProfile?
    var simsSource: SimsSourceInspection?
    var simsPlan: SimsBuildPlan?
    var selectedPackIDs: Set<String> = []
    var packSearch = ""
    var profileLoadError: String?
    var localDisplayName = SimsLocalDisplayName.defaultValue

    @ObservationIgnored private var activeOperation: UUID?
    @ObservationIgnored private var operationTask: Task<Void, Never>?
    @ObservationIgnored private var planTask: Task<Void, Never>?
    @ObservationIgnored private var planID: UUID?
    @ObservationIgnored private var didStart = false
    @ObservationIgnored private let engine = PortEngine()
    @ObservationIgnored var exportPreferences: () throws -> CompanionPreferences? = { nil }
    @ObservationIgnored var onExportFinished: ((URL) -> Void)?
    @ObservationIgnored var externalOperationIsActive: () -> Bool = { false }
    @ObservationIgnored var externalDisplayNameIsPending: () -> Bool = { false }
    @ObservationIgnored var onMacSourceInspected: ((URL, URL) -> Void)?

    let profiles: [FixProfile] = [
        .init(id: "loader", title: "Start & Laden", symbol: "bolt.shield", description: "Bereinigte Bibliotheksverweise aus dem KravaSign-Fix bleiben im Laufzeitmodul enthalten.", version: "1.28.1"),
        .init(id: "touch", title: "Touch & Eingaben", symbol: "hand.draw", description: "Touch, Pencil, Maus und Tastatur; proportionaler Scrollweg und abgesicherter Abschluss schneller Wischer.", version: "1.29"),
        .init(id: "menus", title: "Menüs & Scrollen", symbol: "scroll", description: "Kontextlisten und letzte Scrollstrecke bei verschachtelten Aufrufen. Build und drei Abschlussprüfungen bestanden.", version: "1.30"),
        .init(id: "content", title: "Automatische Pack-Erkennung", symbol: "shippingbox", description: "Kompatible vollständige Pack-/Delta-Paare auch ohne hinterlegten Einzeleintrag erkennen. Spieldaten ins IPA einbauen oder später über die Dateien-App ergänzen.", version: "1.32")
    ]

    var isMacSource: Bool { source?.platform.contains("macOS") == true }
    var isSimsBuild: Bool { simsSource != nil }
    var isSimsWorkflow: Bool { source?.isDeviceIOS != true }
    var isRuntimeOnly: Bool { isSimsWorkflow && contentMode == .filesApp }
    var canExport: Bool {
        guard !isBusy, !isPlanning, !externalOperationIsActive(), !externalDisplayNameIsPending() else { return false }
        if source?.isDeviceIOS == true { return source?.issues.isEmpty == true }
        if contentMode == .filesApp { return runtimeProfile != nil && simsPlan?.contentMode == .filesApp && simsPlan?.localDisplayName == localDisplayName }
        return simsSource?.compatible == true && simsPlan?.contentMode == .embedded && runtimeProfile != nil && simsPlan?.localDisplayName == localDisplayName
    }
    var canChoosePacks: Bool { !isBusy && !externalOperationIsActive() && (isMacSource || source?.isDeviceIOS == true) }
    var canCancel: Bool { isBusy && !isCancelling && operationTask != nil }
    var displayedVersion: String { simsSource?.gameVersion ?? source?.version ?? "—" }
    var sizeLabel: String { byteLabel(simsSource?.baseByteCount ?? Int64(source?.byteCount ?? 0)) }
    var packRows: [SimsPackInspection] { simsSource?.packs ?? [] }
    var validPackCount: Int { packRows.filter(\.valid).count }
    var invalidPackCount: Int { packRows.filter { !$0.valid }.count }
    var discoveredValidPackCount: Int { packRows.filter { $0.origin == .discovered && $0.valid }.count }
    var selectedPackCount: Int { selectedPackIDs.count }
    var selectedPackBytes: Int64 {
        packRows.filter { selectedPackIDs.contains($0.id) }.reduce(0) { $0 + $1.fullByteCount + $1.deltaByteCount }
    }
    var selectedFullBytes: Int64 {
        packRows.filter { selectedPackIDs.contains($0.id) }.reduce(0) { $0 + $1.fullByteCount }
    }
    var selectedDeltaBytes: Int64 {
        packRows.filter { selectedPackIDs.contains($0.id) }.reduce(0) { $0 + $1.deltaByteCount }
    }
    var libraryByteCount: Int64 { (simsSource?.baseByteCount ?? 0) + selectedPackBytes }
    var plannedContentBytes: Int64 { simsPlan?.contentByteCount ?? (contentMode == .embedded ? libraryByteCount : 0) }
    var filteredPackRows: [SimsPackInspection] {
        let query = packSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? packRows : packRows.filter { $0.id.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query) }
    }
    var allValidSelected: Bool { validPackCount > 0 && selectedPackIDs.count == validPackCount }
    var runtimeVersion: String { runtimeProfile?.runtimeVersion ?? "1.35" }
    var supportedGameVersion: String { runtimeProfile?.supportedGameVersion ?? "1.130.60.1230" }

    func byteLabel(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    func setLocalDisplayName(_ value: String) {
        guard let normalized = try? SimsLocalDisplayName.normalized(value), normalized != localDisplayName else { return }
        localDisplayName = normalized
        planTask?.cancel()
        planID = UUID()
        simsPlan = nil
        lastExport = nil
        if !isBusy { refreshPlan() }
    }

    func start() {
        guard !didStart else { return }
        didStart = true
        if let index = CommandLine.arguments.firstIndex(of: "--inspect-path"), CommandLine.arguments.count > index + 1 {
            inspect(URL(fileURLWithPath: CommandLine.arguments[index + 1]))
            return
        }
        Task {
            do {
                _ = try await loadProfile()
                if !isBusy { refreshPlan() }
            } catch { profileLoadError = error.localizedDescription }
        }
    }

    private func loadProfile() async throws -> SimsProfile {
        if let runtimeProfile { return runtimeProfile }
        guard let resources = Bundle.main.resourceURL?.appendingPathComponent("Sims4", isDirectory: true) else {
            throw PortError.invalid("Das integrierte Sims-4-Portierungsprofil fehlt. Bitte die vollständige App „sims.“ verwenden.")
        }
        let profile = try await engine.loadSimsProfile(at: resources)
        runtimeProfile = profile
        profileLoadError = nil
        return profile
    }

    func chooseSource() {
        guard !isBusy, !externalOperationIsActive() else { return }
        let panel = NSOpenPanel()
        panel.title = L("Sims-4-Installation auswählen", "Choose a Sims 4 installation")
        panel.message = L("Wähle deine Mac-Installation von Sims 4 oder einen vorhandenen iOS-Build (.app).", "Choose your Sims 4 Mac installation or an existing iOS build (.app).")
        panel.prompt = L("Auswählen", "Choose")
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { inspect(url) }
    }

    func inspect(_ url: URL, packsRootOverride: URL? = nil) {
        guard !isBusy, !externalOperationIsActive() else { return }
        planTask?.cancel()
        source = nil
        simsSource = nil
        simsPlan = nil
        detectedFixVersion = nil
        sourceURL = url
        packs = []
        packsURL = nil
        hasInspectedPacks = false
        selectedPackIDs = []
        packSearch = ""
        lastExport = nil
        isPlanning = false
        let operation = beginOperation(status: "Installation wird geprüft …", activity: ["Prüfe \(url.lastPathComponent)"])
        operationTask = Task {
            do {
                let result = try await engine.inspect(app: url)
                try Task.checkCancellation()
                guard activeOperation == operation else { return }
                source = result
                activity.append("\(result.fileCount) Dateien · \(result.platform)")
                if result.platform.contains("macOS") {
                    let profile = try await loadProfile()
                    let inspected = try await engine.inspectSimsSource(macApp: url, packsRoot: packsRootOverride, profile: profile)
                    try Task.checkCancellation()
                    guard activeOperation == operation else { return }
                    applySimsInspection(inspected)
                    let plan: SimsBuildPlan
                    if contentMode == .filesApp {
                        plan = try await engine.planSimsRuntime(profile: profile, localDisplayName: localDisplayName)
                    } else {
                        plan = try await engine.planSimsBuild(source: inspected, selectedPackIDs: selectedPackIDs, profile: profile, contentMode: .embedded, localDisplayName: localDisplayName)
                    }
                    try Task.checkCancellation()
                    guard activeOperation == operation else { return }
                    simsPlan = plan
                    status = inspected.compatible ? "Installation passt zum Portierungsprofil" : "Installation benötigt Aufmerksamkeit"
                    activity.append("Spielversion \(inspected.gameVersion) · \(inspected.packs.count) Packs erfasst")
                    activity.append("\(selectedPackIDs.count) gültige Packs ausgewählt · Laufzeit \(profile.runtimeVersion)")
                    activity.append(contentsOf: inspected.issues)
                } else {
                    detectedFixVersion = await FixVerifier.shared.version(in: url)
                    try Task.checkCancellation()
                    guard activeOperation == operation else { return }
                    status = result.isDeviceIOS ? "iOS-Build erkannt" : "\(result.platform)-Build erkannt"
                    activity.append("Version \(result.version)")
                    if let detectedFixVersion { activity.append("Bekanntes Kompatibilitätsmodul \(detectedFixVersion) erkannt.") }
                    activity.append(contentsOf: result.issues)
                }
            } catch {
                record(error, operation: operation, failureStatus: "Installation konnte nicht vorbereitet werden")
            }
            finishOperation(operation)
        }
    }

    private func applySimsInspection(_ inspected: SimsSourceInspection) {
        simsSource = inspected
        packsURL = inspected.packsRootURL
        selectedPackIDs = Set(inspected.packs.filter(\.valid).map(\.id))
        hasInspectedPacks = true
    }

    func choosePacks() {
        guard canChoosePacks else { return }
        let panel = NSOpenPanel()
        panel.title = L("Deinen Pack-Ordner auswählen", "Choose your pack folder")
        panel.message = isMacSource ? L("Wähle den Ordner mit deinen gekauften Packs. Passende Delta-Dateien werden in der ausgewählten Sims-Installation geprüft.", "Choose the folder containing your purchased packs. Matching Delta files will be checked in the selected Sims installation.") : L("Erfasse lokale Packs. Die vorhandenen Spielinhalte eines iOS-Builds bleiben beim Export erhalten.", "Find local packs. The existing game content of an iOS build is preserved during export.")
        panel.prompt = L("Auswählen", "Choose")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        inspectPacks(url)
    }

    func inspectPacks(_ url: URL) {
        guard !isBusy, !externalOperationIsActive(), let sourceURL else { return }
        planTask?.cancel()
        packsURL = url
        packs = []
        simsPlan = nil
        selectedPackIDs = []
        hasInspectedPacks = false
        isPlanning = false
        let hadMacSource = isMacSource
        if hadMacSource { simsSource = nil }
        lastExport = nil
        let operation = beginOperation(status: "Packs und Delta-Dateien werden geprüft …", activity: ["Prüfe Inhalte: \(url.path)"])
        operationTask = Task {
            do {
                if hadMacSource {
                    let profile = try await loadProfile()
                    let inspected = try await engine.inspectSimsSource(macApp: sourceURL, packsRoot: url, profile: profile)
                    try Task.checkCancellation()
                    guard activeOperation == operation else { return }
                    applySimsInspection(inspected)
                    let plan: SimsBuildPlan
                    if contentMode == .filesApp {
                        plan = try await engine.planSimsRuntime(profile: profile, localDisplayName: localDisplayName)
                    } else {
                        plan = try await engine.planSimsBuild(source: inspected, selectedPackIDs: selectedPackIDs, profile: profile, contentMode: .embedded, localDisplayName: localDisplayName)
                    }
                    try Task.checkCancellation()
                    guard activeOperation == operation else { return }
                    simsPlan = plan
                    status = "\(inspected.packs.count) Packs geprüft · \(selectedPackIDs.count) ausgewählt"
                    activity.append(status)
                    activity.append(contentsOf: inspected.issues)
                } else {
                    let inspected = try await engine.scanPacks(at: url)
                    try Task.checkCancellation()
                    guard activeOperation == operation else { return }
                    packs = inspected
                    hasInspectedPacks = true
                    status = "\(packs.count) lokale Packs gefunden"
                }
            } catch {
                record(error, operation: operation, failureStatus: "Inhalte konnten nicht vorbereitet werden")
            }
            finishOperation(operation)
        }
    }

    func isPackSelected(_ id: String) -> Bool { selectedPackIDs.contains(id) }

    func setPack(_ id: String, selected: Bool) {
        guard !isBusy, !externalOperationIsActive(), let pack = packRows.first(where: { $0.id == id }), pack.valid else { return }
        if selected { selectedPackIDs.insert(id) } else { selectedPackIDs.remove(id) }
        refreshPlan()
    }

    func selectAllValidPacks() {
        guard !isBusy, !externalOperationIsActive() else { return }
        selectedPackIDs = Set(packRows.filter(\.valid).map(\.id))
        refreshPlan()
    }

    func clearPackSelection() {
        guard !isBusy, !externalOperationIsActive() else { return }
        selectedPackIDs = []
        refreshPlan()
    }

    func setContentMode(_ mode: SimsContentMode) {
        guard !isBusy, !externalOperationIsActive() else { return }
        contentMode = mode
        refreshPlan()
    }

    func prepareManualExport() {
        guard !isBusy, !externalOperationIsActive(), isSimsWorkflow else { return }
        contentMode = .filesApp
        selection = .export
        refreshPlan()
    }

    private func refreshPlan() {
        guard !isBusy, let runtimeProfile else { return }
        planTask?.cancel()
        planID = UUID()
        lastExport = nil
        let sourceForPlan = simsSource
        guard contentMode == .filesApp || sourceForPlan != nil else {
            simsPlan = nil
            isPlanning = false
            return
        }
        planTask?.cancel()
        let id = UUID()
        planID = id
        simsPlan = nil
        lastExport = nil
        errorMessage = nil
        isPlanning = true
        let selected = selectedPackIDs
        let mode = contentMode
        let name = localDisplayName
        planTask = Task {
            do {
                let plan: SimsBuildPlan
                if mode == .filesApp {
                    plan = try await engine.planSimsRuntime(profile: runtimeProfile, localDisplayName: name)
                } else if let sourceForPlan {
                    plan = try await engine.planSimsBuild(source: sourceForPlan, selectedPackIDs: selected, profile: runtimeProfile, contentMode: .embedded, localDisplayName: name)
                } else {
                    throw PortError.invalid("Für eingebaute Inhalte ist eine passende Mac-Installation erforderlich.")
                }
                try Task.checkCancellation()
                guard planID == id, localDisplayName == name else { return }
                simsPlan = plan
            } catch is CancellationError {
                // The latest selection owns the next plan.
            } catch {
                guard planID == id else { return }
                errorMessage = error.localizedDescription
            }
            guard planID == id else { return }
            isPlanning = false
        }
    }

    func exportApp() {
        guard canExport else { return }
        let sourceURL = sourceURL
        let plan = simsPlan
        let building = isSimsWorkflow
        let panel = NSSavePanel()
        panel.title = building ? L("Sims-4-Port erstellen", "Build the Sims 4 port") : L("Unsignierten iOS-Build exportieren", "Export an unsigned iOS build")
        panel.prompt = L("Exportieren", "Export")
        let version = building ? runtimeVersion : (source?.version ?? "1")
        panel.nameFieldStringValue = "\(building ? "TheSims4" : (source?.name ?? "Port"))-\(version)-unsigned.\(exportFormat)"
        panel.allowedContentTypes = [UTType(filenameExtension: exportFormat) ?? .zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        lastExport = nil
        selection = .export
        let operation = beginOperation(status: building ? "Port wird vorbereitet …" : "Export wird vorbereitet …", activity: ["Exportziel: \(destination.path)"])
        operationTask = Task { [self] in
            let (events, continuation) = AsyncStream<ExportEvent>.makeStream()
            let eventConsumer = Task { @MainActor [weak self] in
                for await event in events {
                    guard let self, self.activeOperation == operation, self.isBusy, !self.isCancelling else { continue }
                    self.applyExportEvent(event)
                }
            }
            let progress: @Sendable (ExportEvent) -> Void = { event in
                continuation.yield(event)
            }
            var output: URL?
            var exportError: Error?
            do {
                if building, let plan {
                    let receipt = try await engine.buildSims(plan: plan, to: destination, preferences: try exportPreferences(), onProgress: progress)
                    output = receipt.archiveURL
                } else if let sourceURL {
                    output = try await engine.export(app: sourceURL, to: destination, onProgress: progress)
                } else {
                    throw PortError.invalid("Bitte eine passende Installation oder das integrierte Laufzeitprofil auswählen.")
                }
            } catch {
                exportError = error
            }
            continuation.finish()
            await eventConsumer.value
            guard activeOperation == operation else { return }
            if let exportError {
                record(exportError, operation: operation, failureStatus: "Export nicht abgeschlossen")
            } else if let output {
                lastExport = output
                onExportFinished?(output)
                status = "Archiv geprüft und exportiert"
                activity.append("Fertig: \(output.lastPathComponent)")
            }
            finishOperation(operation)
        }
    }

    func cancelOperation() {
        guard canCancel else { return }
        isCancelling = true
        status = "Vorgang wird abgebrochen …"
        exportCompletedBytes = nil
        exportTotalBytes = nil
        exportDetail = nil
        activity.append("Abbruch angefordert. Die Arbeitskopie wird bereinigt.")
        operationTask?.cancel()
    }

    private func beginOperation(status: String, activity: [String]) -> UUID {
        let operation = UUID()
        activeOperation = operation
        isBusy = true
        isCancelling = false
        errorMessage = nil
        self.status = status
        self.activity = activity
        exportCompletedBytes = nil
        exportTotalBytes = nil
        exportDetail = nil
        return operation
    }

    private func applyExportEvent(_ event: ExportEvent) {
        let stageChanged = status != event.stage
        status = event.stage
        exportCompletedBytes = event.completedBytes
        exportTotalBytes = event.totalBytes
        exportDetail = event.stage == "Datenübernahme" ? event.message : nil
        guard event.completedBytes == nil || (event.stage == "Datenübernahme" && stageChanged) else { return }
        activity.append(event.message)
        if activity.count > 500 { activity.removeFirst(activity.count - 500) }
    }

    private func finishOperation(_ operation: UUID) {
        guard activeOperation == operation else { return }
        activeOperation = nil
        isBusy = false
        isCancelling = false
        exportCompletedBytes = nil
        exportTotalBytes = nil
        exportDetail = nil
        operationTask = nil
        if errorMessage == nil, let simsSource, let sourceURL {
            onMacSourceInspected?(sourceURL, simsSource.packsRootURL ?? sourceURL.deletingLastPathComponent().appending(path: "The Sims 4 Packs"))
        }
        if isSimsWorkflow && simsPlan?.localDisplayName != localDisplayName && runtimeProfile != nil {
            refreshPlan()
        }
    }

    private func record(_ error: Error, operation: UUID, failureStatus: String) {
        guard activeOperation == operation else { return }
        if error is CancellationError || Task.isCancelled {
            status = "Vorgang abgebrochen"
            activity.append("Vorgang abgebrochen. Die Quelldateien bleiben unverändert.")
        } else {
            errorMessage = error.localizedDescription
            status = failureStatus
            activity.append(error.localizedDescription)
        }
    }

    func revealExport() {
        if let lastExport { NSWorkspace.shared.activateFileViewerSelecting([lastExport]) }
    }

    func revealSource() {
        if let sourceURL { NSWorkspace.shared.activateFileViewerSelecting([sourceURL]) }
    }
}

actor FixVerifier {
    static let shared = FixVerifier()
    func version(in app: URL) -> String? {
        let target = app.appendingPathComponent("Frameworks/SimsCompat.dylib")
        guard target.resolvingSymlinksInPath().path.hasPrefix(app.resolvingSymlinksInPath().path + "/"),
              let size = try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 4_000_000,
              let data = try? Data(contentsOf: target) else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        switch digest {
        case "d384b725dc5d407dd71b6545a9aef54d6d4fd386b1cbc1c1ce20142f8d5ec046": return "1.29"
        case "d51fa5eacf10bb652cbb514878a361f7fc91e80797be6a1ab24dbdece2255f63": return "1.30"
        case "942be1dc2ae0927ad2c27dfe0688d01da97f532402e134cffd83d6a62f4062cd": return "1.31"
        case "ffa30d7182c8b612c2f1e30037e77dd83baaa37eb105b125a5e319bf4f251014": return "1.32"
        case "b0e3b548604a0dbd08f17d131ae461873468daa58c768b5966066e226016d364": return "1.33"
        default: return nil
        }
    }
}

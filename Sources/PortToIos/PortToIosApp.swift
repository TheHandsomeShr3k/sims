import PortCore
import AppKit
import SwiftUI

@main
struct PortToIosApp: App {
    @NSApplicationDelegateAdaptor(SimsApplicationDelegate.self) private var lifecycle
    @State private var model = AppModel()
    @State private var macModel = MacModesModel()
    @State private var updates = GitHubUpdatesModel()
    @State private var companion = CompanionModel()
    @State private var connected = false

    var body: some Scene {
        Window("sims.", id: "main") {
            ContentView(model: model, macModel: macModel, companion: companion, updates: updates)
                .frame(minWidth: 960, minHeight: 710)
                .onAppear { connectModels() }
        }
        .defaultSize(width: 1160, height: 850)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(L("App auswählen …", "Choose app…"), action: model.chooseSource)
                    .keyboardShortcut("o").disabled(model.isBusy || macModel.isBusy || updates.blocksQuit)
                Button(L("Inhalte auswählen …", "Choose content…"), action: model.choosePacks)
                    .keyboardShortcut("o", modifiers: [.command, .shift]).disabled(!model.canChoosePacks)
            }
            CommandMenu(L("Arbeitsbereich", "Workspace")) {
                ForEach(WorkspacePage.allCases) { page in
                    Button(pageTitle(page)) { model.selection = page }
                }
                Divider()
                Button(L("Unsigniert exportieren …", "Export unsigned…"), action: model.exportApp)
                    .keyboardShortcut("e").disabled(!model.canExport)
                Button(L("Export im Finder anzeigen", "Show export in Finder"), action: model.revealExport)
                    .disabled(model.lastExport == nil)
                Button(L("Export abbrechen", "Cancel export"), action: model.cancelOperation)
                    .keyboardShortcut(".").disabled(!model.canCancel)
                Divider()
                Button(L("Dateien-App-Anleitung", "Files app guide")) { model.showFileGuide = true }
            }
            CommandGroup(replacing: .appInfo) {
                Button(L("Über sims.", "About sims.")) {
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [.applicationName: "sims."])
                }
            }
        }
    }

    private func connectModels() {
        guard !connected else { return }
        connected = true
        model.externalOperationIsActive = { macModel.isBusy || updates.blocksQuit || companion.busy || companion.preferencesDirty || !companion.preferencesReady }
        model.externalDisplayNameIsPending = { macModel.hasUnsavedDisplayName }
        macModel.externalOperationIsActive = { model.isBusy || model.isPlanning || updates.blocksQuit || companion.busy }
        updates.configureOperationGuard { model.isBusy || model.isPlanning || macModel.isBusy || companion.busy }
        companion.externalBusy = { model.isBusy || model.isPlanning || macModel.isBusy || updates.blocksQuit }
        companion.protectedPaths = { [macModel.selectedMacAppURL, macModel.selectedPacksURL] + [updates.staged?.directory, macModel.selectedProfile.map { URL(fileURLWithPath: $0.statePath) }].compactMap { $0 } }
        model.exportPreferences = {
            guard companion.preferencesReady, !companion.preferencesDirty else { throw PortError.invalid("Bitte Bildschirm- und Touch-Einstellungen speichern oder reparieren.") }
            return companion.savedPreferences
        }
        model.onExportFinished = { companion.registerExport($0) }
        macModel.beforeMutation = { reason in try await companion.automaticBackup(reason: reason) }
        updates.beforeInstall = { try await companion.automaticBackup(reason: "Vor App-Update / before app update") }
        macModel.onProfileChanged = { app, packs in
            model.setLocalDisplayName(macModel.localDisplayName)
            guard FileManager.default.fileExists(atPath: app.path) else { return }
            guard model.sourceURL != app || model.packsURL != packs else { return }
            model.inspect(app, packsRootOverride: packs)
        }
        macModel.onInstallationChanged = { app, packs in
            model.inspect(app, packsRootOverride: packs)
        }
        model.onMacSourceInspected = { app, packs in
            guard macModel.selectedMacAppURL != app || macModel.selectedPacksURL != packs else { return }
            macModel.adoptSource(app: app, packs: packs)
        }
        lifecycle.isOperationActive = { model.isBusy || model.isPlanning || macModel.blocksQuit || updates.blocksQuit || companion.busy }
        lifecycle.prepareForQuit = { updates.prepareForQuit() }
        lifecycle.attachWindowDelegates()
        macModel.start()
        model.start()
        updates.start()
    }

    private func pageTitle(_ page: WorkspacePage) -> String {
        switch page {
        case .saves: L("Spielstände", "Saves")
        case .devices: L("Geräte", "Devices")
        case .controls: L("Bildschirm & Touch", "Display & touch")
        case .storage: L("Speicher", "Storage")
        case .repair: L("Reparatur", "Repair")
        case .project: L("Projekt", "Project")
        case .packs: L("Inhalte & Packs", "Content & packs")
        case .fixes: L("Port-Fixes", "Port fixes")
        case .export: L("iOS-Export", "iOS export")
        case .macModes: L("Spielmodus", "Game mode")
        case .installation: L("Installation", "Installation")
        case .updates: L("Aktualisierungen", "Updates")
        case .profiles: L("Profile & Pfade", "Profiles & paths")
        }
    }
}

/// Mac-mode transactions finish before the controller process may exit.
@MainActor
final class SimsApplicationDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var isOperationActive: () -> Bool = { false }
    var prepareForQuit: () -> Bool = { true }
    private var observingWindows = false

    func attachWindowDelegates() {
        for window in NSApplication.shared.windows where window.canBecomeMain {
            window.delegate = self
        }
        guard !observingWindows else { return }
        observingWindows = true
        NotificationCenter.default.addObserver(self, selector: #selector(windowBecameMain(_:)),
                                               name: NSWindow.didBecomeMainNotification, object: nil)
    }

    @objc private func windowBecameMain(_ notification: Notification) {
        (notification.object as? NSWindow)?.delegate = self
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isOperationActive() else {
            showBusyNotice()
            return .terminateCancel
        }
        return prepareForQuit() ? .terminateNow : .terminateCancel
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isOperationActive() else {
            showBusyNotice()
            return false
        }
        return true
    }

    private func showBusyNotice() {
        let alert = NSAlert()
        alert.messageText = L("Ein Vorgang läuft noch", "An operation is still running")
        alert.informativeText = L("Warte, bis der Vorgang abgeschlossen ist. Einen laufenden Export kannst du vorher in der App abbrechen.",
                                 "Wait for the operation to finish. You can cancel an active export in the app first.")
        alert.addButton(withTitle: L("Zurück zur App", "Back to the app"))
        alert.runModal()
    }
}

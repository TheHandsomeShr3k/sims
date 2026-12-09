import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MacModesView: View {
    @Bindable var model: MacModesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SimsPageHeader(eyebrow: L("AUF DEINEM MAC", "ON YOUR MAC"),
                           title: L("Dein Spiel. Dein Modus.", "Your game. Your mode."),
                           subtitle: L("Wähle, wie du Sims 4 auf deinem Mac starten möchtest.", "Choose how you want to run Sims 4 on your Mac."))
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.currentProfileName).font(SimsTheme.font(18))
                        Text(L("Aktueller Modus", "Current mode") + ": " + model.currentModeText)
                            .font(SimsTheme.font(13, weight: 500)).foregroundStyle(SimsTheme.muted)
                    }
                    Spacer(minLength: 16)
                    Button(L("Status prüfen", "Check status")) { model.refreshStatus() }
                        .buttonStyle(SimsButtonStyle()).disabled(!model.canRefresh)
                }
                .simsPanel()

                LocalDisplayNameEditor(model: model)

                MacMissingOriginalNotice(model: model)

                ForEach(MacGameMode.allCases) { mode in
                    Button {
                        model.selectedMode = mode
                    } label: {
                        HStack(alignment: .top, spacing: 16) {
                            Image(systemName: mode.symbol)
                                .font(.system(size: 23, weight: .medium))
                                .foregroundStyle(model.selectedMode == mode ? SimsTheme.green : SimsTheme.muted)
                                .frame(width: 38, height: 38)
                                .background(SimsTheme.soft, in: RoundedRectangle(cornerRadius: 12))
                            VStack(alignment: .leading, spacing: 7) {
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    Text(mode.title).font(SimsTheme.font(18))
                                    Spacer(minLength: 0)
                                    Text(model.availabilityText(for: mode)).font(SimsTheme.font(12, weight: 500))
                                        .foregroundStyle(SimsTheme.muted)
                                }
                                Text(mode.detail).font(SimsTheme.font(13, weight: 500)).foregroundStyle(SimsTheme.muted)
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            }
                            Image(systemName: model.selectedMode == mode ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 20)).foregroundStyle(model.selectedMode == mode ? SimsTheme.green : SimsTheme.muted)
                        }
                        .foregroundStyle(SimsTheme.ink)
                        .simsPanel(padding: 20)
                        .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(model.selectedMode == mode ? SimsTheme.green : Color.clear, lineWidth: 2))
                        .contentShape(RoundedRectangle(cornerRadius: 24))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isBusy || model.isExternallyBusy)
                    .accessibilityLabel(mode.title)
                    .accessibilityValue(model.selectedMode == mode ? L("Ausgewählt", "Selected") : L("Nicht ausgewählt", "Not selected"))
                    .accessibilityHint(mode.detail)
                }

                HStack(spacing: 12) {
                    Button(L("Vorbereiten", "Prepare")) { model.prepareSelected() }
                        .buttonStyle(SimsButtonStyle()).disabled(!model.canPrepare)
                    Button(L("Modus anwenden", "Apply mode")) { model.applySelected() }
                        .buttonStyle(SimsButtonStyle(primary: true)).disabled(!model.canApply)
                    Spacer(minLength: 0)
                }
                Text(L("Vorbereiten prüft und erstellt den gewählten Zustand. Erst „Modus anwenden“ wechselt deine Installation.", "Prepare checks and creates the selected state. Only Apply mode switches your installation."))
                    .font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                MacOperationStatus(model: model)
                MacRecoveryActions(model: model)
            }
            .padding(.horizontal, 28).padding(.bottom, 28)
        }
        .foregroundStyle(SimsTheme.ink)
    }
}

struct LocalDisplayNameEditor: View {
    @Bindable var model: MacModesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Name im Spiel", "In-game name")).font(SimsTheme.font(16, weight: 800))
            HStack(spacing: 12) {
                TextField(L("Name im Spiel", "In-game name"), text: $model.localDisplayNameDraft)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(L("Name im Spiel", "In-game name"))
                    .onSubmit { save() }
                Button(L("Namen speichern", "Save name"), action: save)
                    .buttonStyle(SimsButtonStyle())
                    .disabled(!model.canEditProfiles || !model.hasUnsavedDisplayName || !model.isValidDisplayNameDraft)
            }
            Text(L("Für den Offline-Modus und neue iOS-Exporte. Online verwendet Sims weiterhin deinen EA-Kontonamen.",
                   "For offline mode and new iOS exports. Online play continues to use your EA account name."))
                .font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.muted)
            if model.hasUnsavedDisplayName {
                Text(model.isValidDisplayNameDraft
                     ? L("Speichere den Namen vor dem Vorbereiten oder Exportieren.", "Save the name before preparing or exporting.")
                     : L("Verwende 1–40 Zeichen ohne Steuer- oder Formatzeichen.",
                         "Use 1–40 characters without control or format characters."))
                    .font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.warning)
            }
            if model.supportedVersion == "1.129.39.1230" {
                Text(L("Diese Mac-Spielversion kann den gewählten Namen im Offline-Modus noch nicht anwenden. Neue iOS-Exporte übernehmen ihn.",
                       "This Mac game version cannot apply the chosen name in offline mode yet. New iOS exports use it."))
                    .font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.muted)
            }
            if let active = model.activeLocalDisplayName {
                Text(L("Aktiv im Offline-Spiel: \(active)", "Active offline name: \(active)"))
                    .font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.green)
            }
            if let error = model.profileError {
                Text(LT(error)).font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.warning)
            }
        }
        .simsPanel(padding: 20)
    }

    private func save() {
        guard model.canEditProfiles, model.hasUnsavedDisplayName, model.isValidDisplayNameDraft else { return }
        model.saveLocalDisplayName(model.localDisplayNameDraft)
    }
}

struct MacInstallationView: View {
    @Bindable var model: MacModesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SimsPageHeader(eyebrow: L("ALLES AN SEINEM PLATZ", "EVERYTHING IN PLACE"),
                           title: L("Deine Installation", "Your installation"),
                           subtitle: L("Spiel, Packs und Sicherung für das ausgewählte Profil.", "Game, packs and backup for the selected profile."))
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 18) {
                    pathRow(L("Spiel-App", "Game application"), value: model.selectedMacAppURL.path, symbol: "app")
                    Divider().overlay(SimsTheme.line)
                    pathRow(L("Packs-Ordner", "Packs folder"), value: model.selectedPacksURL.path, symbol: "shippingbox")
                    Divider().overlay(SimsTheme.line)
                    pathRow(L("Sicherungsordner", "Backup folder"), value: model.selectedProfile?.statePath ?? "—", symbol: "externaldrive")
                    Divider().overlay(SimsTheme.line)
                    HStack {
                        Text(L("Geprüfte Spielversion", "Checked game version")).font(SimsTheme.font(13, weight: 500))
                        Spacer()
                        Text(model.supportedVersion).font(SimsTheme.font(14)).textSelection(.enabled)
                    }
                    HStack {
                        Text(L("Original-Sicherung", "Original backup")).font(SimsTheme.font(13, weight: 500))
                        Spacer()
                        Text(model.hasUnmanagedLocalMode ? L("Fehlt", "Missing") : model.backupPath.isEmpty ? L("Noch nicht bestätigt", "Not confirmed yet") : L("Vorhanden", "Available"))
                            .font(SimsTheme.font(14))
                    }
                    if !model.backupPath.isEmpty {
                        Text(LT(model.backupPath)).font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.muted).textSelection(.enabled)
                    }
                }.simsPanel()
                MacMissingOriginalNotice(model: model)
                HStack(spacing: 12) {
                    Button(L("Installation prüfen", "Validate installation")) { model.validateInstallation() }
                        .buttonStyle(SimsButtonStyle(primary: true)).disabled(!model.canRefresh)
                    Button(L("Pfade bearbeiten", "Edit locations")) { model.beginEditProfile() }
                        .buttonStyle(SimsButtonStyle()).disabled(!model.canEditProfiles)
                }
                MacOperationStatus(model: model)
                MacRecoveryActions(model: model)
            }.padding(.horizontal, 28).padding(.bottom, 28)
        }
        .foregroundStyle(SimsTheme.ink)
        .sheet(item: $model.editorProfile) { profile in
            MacProfileEditor(model: model, initial: profile)
        }
    }

    private func pathRow(_ title: String, value: String, symbol: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).frame(width: 22).foregroundStyle(SimsTheme.green)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(SimsTheme.font(14))
                Text(LT(value)).font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.muted)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}

struct MacProfilesView: View {
    @Bindable var model: MacModesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SimsPageHeader(eyebrow: L("DEINE SPIELORTE", "YOUR GAME LOCATIONS"),
                           title: L("Installationsprofile", "Installation profiles"),
                           subtitle: L("Ein gemeinsames Profil für Mac-Spielmodus und iOS-Export.", "One shared profile for Mac game modes and iOS export."))
            VStack(alignment: .leading, spacing: 20) {
                ForEach(model.profiles) { profile in
                    Button { model.selectProfile(profile.id) } label: {
                        HStack(alignment: .top, spacing: 14) {
                            Image(systemName: profile.id == model.selectedProfile?.id ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 21)).foregroundStyle(profile.id == model.selectedProfile?.id ? SimsTheme.green : SimsTheme.muted)
                            VStack(alignment: .leading, spacing: 7) {
                                Text(profile.name).font(SimsTheme.font(18))
                                Text(LT(profile.appPath)).font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.muted)
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                            if profile.id == model.selectedProfile?.id {
                                Text(L("Ausgewählt", "Selected")).font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.green)
                            }
                        }.foregroundStyle(SimsTheme.ink).simsPanel()
                    }
                    .buttonStyle(.plain).disabled(!model.canEditProfiles)
                    .accessibilityLabel(profile.name)
                    .accessibilityValue(profile.id == model.selectedProfile?.id ? L("Ausgewählt", "Selected") : L("Nicht ausgewählt", "Not selected"))
                }
                HStack(spacing: 12) {
                    Button(L("Neues Profil", "New profile")) { model.beginNewProfile() }
                        .buttonStyle(SimsButtonStyle(primary: true)).disabled(!model.canEditProfiles)
                    Button(L("Auswahl bearbeiten", "Edit selected")) { model.beginEditProfile() }
                        .buttonStyle(SimsButtonStyle()).disabled(!model.canEditProfiles)
                }
                SimsNotice(title: L("Deine Spielstände bleiben bei dir", "Your saves stay in place"),
                           message: L("Profile merken Bezeichnungen und Speicherorte. Sie wechseln keine Spielstände, Mods oder EA-Anmeldungen. Profile derselben Installation teilen ihre Sicherung.", "Profiles remember labels and locations. They do not switch saves, mods or EA sign-ins. Profiles for the same installation share their backup."), symbol: "folder")
                if let error = model.profileError {
                    SimsNotice(title: L("Profil nicht gespeichert", "Profile not saved"), message: LT(error), symbol: "exclamationmark.triangle", warning: true)
                }
                if model.profiles.isEmpty { MacOperationStatus(model: model) }
            }.padding(.horizontal, 28).padding(.bottom, 28)
        }
        .foregroundStyle(SimsTheme.ink)
        .sheet(item: $model.editorProfile) { profile in
            MacProfileEditor(model: model, initial: profile)
        }
    }
}

private struct MacMissingOriginalNotice: View {
    @Bindable var model: MacModesModel

    var body: some View {
        if model.hasUnmanagedLocalMode {
            VStack(alignment: .leading, spacing: 14) {
                SimsNotice(title: L("Verwaltung wieder einrichten", "Set up management again"),
                           message: L("Der lokale Spielmodus wurde erkannt. Der zugehörige Verwaltungszustand und die vollständige Originalsicherung fehlen. Deshalb bleiben Moduswechsel gesperrt.", "The local game mode was recognized. Its management state and complete original backup are missing, so mode switching remains unavailable."),
                           symbol: "externaldrive.badge.exclamationmark", warning: true)
                Text(L("Wähle eine vollständige, unveränderte Mac-Spiel-App derselben Version auf demselben APFS-Volume wie das installierte Spiel. Sie wird geprüft und als Originalsicherung kopiert. Einzelne Programmdateien oder Code-Backups reichen dafür nicht aus.", "Choose a complete, unmodified Mac game app of the same version on the same APFS volume as the installed game. It will be verified and copied as the original backup. Individual executables or code backups are not sufficient."))
                    .font(SimsTheme.font(13, weight: 500)).foregroundStyle(SimsTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if let original = model.originalBackupURL {
                    Text(LT(original.path)).font(SimsTheme.font(12, weight: 500))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 12) {
                    Button(L("Originalsicherung auswählen …", "Choose original backup …")) { chooseOriginalBackup() }
                        .buttonStyle(SimsButtonStyle()).disabled(!model.canAdoptOriginal)
                    Button(L("Verwaltung wieder einrichten", "Set up management again")) { model.adoptOriginalBackup() }
                        .buttonStyle(SimsButtonStyle(primary: true)).disabled(!model.canImportSelectedOriginal)
                }
                Text(L("Falls keine Originalsicherung mehr existiert, repariere das Spiel zuerst über die EA App und prüfe den Status anschließend erneut. Die Reparatur kann den lokalen Modus ersetzen und eine neuere Spielversion installieren, für die ein aktualisiertes Kompatibilitätsprofil nötig ist.", "If no original backup remains, repair the game through the EA app, then check its status again. Repair may replace the local mode and install a newer game version that needs an updated compatibility profile."))
                    .font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .simsPanel(padding: 20)
        }
    }

    private func chooseOriginalBackup() {
        guard model.canAdoptOriginal else { return }
        let profileID = model.selectedProfile?.id
        let panel = NSOpenPanel()
        panel.title = L("Vollständige Original-App auswählen", "Choose the complete original app")
        panel.message = L("Wähle die unveränderte Mac-Spiel-App derselben Version als Sicherung.", "Choose an unmodified Mac game app of the same version as the backup.")
        panel.prompt = L("Auswählen", "Choose")
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        // Keep SwiftUI's event loop running while AppKit presents the picker.
        // Selection is rechecked because a status/profile may change meanwhile.
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url,
                  model.selectedProfile?.id == profileID else { return }
            model.selectOriginalBackup(url)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
}

private struct MacOperationStatus: View {
    @Bindable var model: MacModesModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.isBusy {
                if let value = model.progressFraction { ProgressView(value: value).tint(SimsTheme.green) }
                else { ProgressView().controlSize(.small) }
            }
            Label(model.outcome, systemImage: model.operationFailed ? "exclamationmark.triangle" : "info.circle")
                .font(SimsTheme.font(13, weight: 500)).foregroundStyle(model.operationFailed ? SimsTheme.warning : SimsTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            if !model.displayedProgress.isEmpty {
                Text(model.displayedProgress).font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.muted)
            }
            if model.isExternallyBusy {
                Text(L("Ein anderer Vorgang läuft. Die Installation kann danach geändert werden.", "Another operation is running. You can change the installation afterwards."))
                    .font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.muted)
            }
            ForEach(Array(model.blockingReasons.enumerated()), id: \.offset) { _, reason in
                Label(reason, systemImage: "lock").font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.warning)
            }
            ForEach(Array(model.preflightErrors.enumerated()), id: \.offset) { _, reason in
                Label(reason, systemImage: "exclamationmark.circle").font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.warning)
            }
            if !model.diagnostic.isEmpty {
                DisclosureGroup(L("Diagnose anzeigen", "Show diagnostics")) {
                    Text(LT(model.diagnostic)).font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                }.font(SimsTheme.font(12, weight: 500))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .simsPanel(padding: 18)
        .accessibilityElement(children: .contain)
    }
}

private struct MacRecoveryActions: View {
    @Bindable var model: MacModesModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.canRecover {
                SimsNotice(title: L("Unterbrochenen Wechsel fortsetzen", "Recover an interrupted switch"),
                           message: L("Setze den unterbrochenen Wechsel auf den vorherigen Zustand zurück. Der Controller prüft vorher erneut, ob Spiel und EA-Prozesse geschlossen sind.", "Restore the state from before the interrupted switch. The controller checks again that the game and EA processes are closed."), symbol: "arrow.uturn.backward", warning: true)
                Button(L("Wechsel wiederherstellen", "Recover switch")) { model.recoverInterruptedChange() }
                    .buttonStyle(SimsButtonStyle())
            }
            Button(L("Original wiederherstellen", "Restore original")) { model.restoreOriginal() }
                .buttonStyle(SimsButtonStyle()).disabled(!model.canRestore)
        }
    }
}

private struct MacProfileEditor: View {
    @Bindable var model: MacModesModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: InstallationProfile

    init(model: MacModesModel, initial: InstallationProfile) {
        self.model = model
        _draft = State(initialValue: initial)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(L("Installationsprofil", "Installation profile")).font(SimsTheme.font(25, weight: 700))
            Form {
                TextField(L("Profilname", "Profile name"), text: $draft.name)
                TextField(L("Name im Spiel", "In-game name"), text: $draft.localDisplayName)
                pathField(L("Spiel-App", "Game application"), path: draft.appPath, kind: .app)
                pathField(L("Packs-Ordner", "Packs folder"), path: draft.packsPath, kind: .packs)
                pathField(L("Sicherungsordner", "Backup folder"), path: draft.statePath, kind: .state)
            }.formStyle(.grouped).scrollContentBackground(.hidden)
            Text(L("Lokale Modi erwarten „The Sims 4 Packs“ neben der Spiel-App. Für eine andere Installation mit eigener Sicherung lege ein neues Profil an.", "Local modes expect The Sims 4 Packs next to the game application. Create a new profile for another installation with its own backup."))
                .font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.muted)
            if let error = model.profileError {
                Text(LT(error)).font(SimsTheme.font(12, weight: 500)).foregroundStyle(SimsTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(L("Abbrechen", "Cancel")) { dismiss() }
                    .buttonStyle(SimsButtonStyle()).keyboardShortcut(.cancelAction).disabled(model.isBusy)
                Spacer()
                Button(L("Profil speichern", "Save profile")) {
                    draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    model.saveEditedProfile(draft)
                }.buttonStyle(SimsButtonStyle(primary: true)).disabled(!model.canEditProfiles)
            }
        }
        .padding(28).frame(minWidth: 600, idealWidth: 660, minHeight: 470)
        .background(SimsTheme.background).foregroundStyle(SimsTheme.ink)
        .interactiveDismissDisabled(model.isBusy)
    }
    private enum PathKind { case app, packs, state }
    private func pathField(_ title: String, path: String, kind: PathKind) -> some View {
        LabeledContent(title) {
            HStack {
                Text(LT(path)).font(SimsTheme.font(12, weight: 500)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    .help(LT(path))
                Button(L("Wählen …", "Choose …")) { choosePath(kind) }
                    .disabled(!model.canEditProfiles)
            }
        }
    }
    private func choosePath(_ kind: PathKind) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = kind == .app
        panel.canChooseDirectories = kind != .app
        panel.canCreateDirectories = kind == .state
        switch kind {
        case .app:
            panel.title = L("Die Sims 4.app wählen", "Choose The Sims 4.app")
            panel.allowedContentTypes = [.applicationBundle]
            panel.directoryURL = URL(fileURLWithPath: draft.appPath).deletingLastPathComponent()
        case .packs:
            panel.title = L("Packs-Ordner wählen", "Choose the packs folder")
            panel.directoryURL = URL(fileURLWithPath: draft.packsPath)
        case .state:
            panel.title = L("Sicherungsordner wählen", "Choose the backup folder")
            panel.directoryURL = URL(fileURLWithPath: draft.statePath)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = InstallationProfile.normalize(url.path)
        switch kind {
        case .app:
            draft.appPath = path
            draft.packsPath = InstallationProfile.defaultPacks(for: path)
            draft.statePath = model.profiles.first(where: { InstallationProfile.installationKey($0.appPath) == InstallationProfile.installationKey(path) })?.statePath ?? InstallationProfile.defaultState(for: path)
        case .packs: draft.packsPath = path
        case .state: draft.statePath = path
        }
    }
}

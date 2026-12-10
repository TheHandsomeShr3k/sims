import AppKit
import PortCore
import SwiftUI

struct ContentView: View {
    @Bindable var model: AppModel
    @Bindable var macModel: MacModesModel
    @Bindable var companion: CompanionModel
    @Bindable var updates: GitHubUpdatesModel
    @Bindable private var language = LanguageSettings.shared
    @State private var visibility = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $visibility) {
            sidebar.navigationSplitViewColumnWidth(min: 218, ideal: 236, max: 270)
        } detail: {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) {
                        if isPortPage, let error = model.errorMessage {
                            SimsNotice(title: L("Das hat noch nicht geklappt", "Something needs attention"),
                                       message: LT(error), symbol: "exclamationmark.triangle", warning: true)
                                .padding(28)
                        }
                        page
                    }.frame(maxWidth: .infinity, alignment: .topLeading)
                }
                footer
            }
            .background(SimsTheme.background)
            .navigationTitle("sims.")
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    Picker(L("Sprache", "Language"), selection: $language.language) {
                        Text("DE").tag(AppLanguage.de)
                        Text("EN").tag(AppLanguage.en)
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 100)
                    .accessibilityLabel(L("Sprache", "Language"))
                }
            }
        }
        .font(SimsTheme.font(15))
        .foregroundStyle(SimsTheme.ink)
        .tint(SimsTheme.green)
        .environment(\.locale, language.language.locale)
        .sheet(isPresented: $model.showFileGuide) { FileTransferGuide(model: model) }
    }

    private var isPortPage: Bool {
        [.project, .packs, .fixes, .export].contains(model.selection)
    }

    @ViewBuilder private var page: some View {
        switch model.selection {
        case .saves, .devices, .controls, .storage, .repair: CompanionView(model: companion, macModel: macModel, page: model.selection)
        case .macModes: MacModesView(model: macModel)
        case .installation: MacInstallationView(model: macModel)
        case .profiles: MacProfilesView(model: macModel)
        case .updates: GitHubUpdatesView(model: updates)
        case .project: ProjectView(model: model).disabled(macModel.isBusy)
        case .packs: PacksView(model: model).disabled(macModel.isBusy)
        case .fixes: FixesView(model: model)
        case .export: ExportView(model: model, macModel: macModel).disabled(macModel.isBusy)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            SimsWordmark().padding(.leading, 14).padding(.top, 16)
            Text(L("Deine Sims. Ein Zuhause.", "Your Sims. One home."))
                .font(SimsTheme.font(12)).foregroundStyle(SimsTheme.muted)
                .padding(.leading, 24).padding(.bottom, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    section(L("Auf diesem Mac", "On this Mac"))
                    navigation(.macModes, L("Spielmodus", "Game mode"), "desktopcomputer")
                    navigation(.installation, L("Installation", "Installation"), "internaldrive")
                    section(L("Dein Spiel", "Your game"))
                    navigation(.saves, L("Spielstände", "Saves"), "externaldrive.badge.timemachine")
                    navigation(.devices, L("Geräte", "Devices"), "ipad.and.iphone")
                    navigation(.controls, L("Bildschirm & Touch", "Display & touch"), "hand.draw")
                    navigation(.storage, L("Speicher", "Storage"), "internaldrive")
                    navigation(.repair, L("Reparatur", "Repair"), "wrench.and.screwdriver")
                    section("PortToIos")
                    navigation(.project, L("Projekt", "Project"), "folder")
                    navigation(.packs, L("Inhalte & Packs", "Content & packs"), "shippingbox")
                    navigation(.fixes, L("Port-Fixes", "Port fixes"), "wrench.and.screwdriver")
                    navigation(.export, L("iOS-Export", "iOS export"), "ipad.and.iphone")
                    section(L("sims. aktuell halten", "Keep sims. up to date"))
                    navigation(.updates, L("Aktualisierungen", "Updates"), "arrow.triangle.2.circlepath")
                }.padding(.horizontal, 12).padding(.bottom, 12)
            }
            navigation(.profiles, L("Profile & Pfade", "Profiles & paths"), "slider.horizontal.3")
                .padding(.horizontal, 12).padding(.bottom, 16)
        }
        .background(SimsTheme.sidebar)
    }

    private func section(_ title: String) -> some View {
        Text(title).font(SimsTheme.font(12, weight: 700)).foregroundStyle(SimsTheme.muted)
            .padding(.leading, 12).padding(.top, 15).padding(.bottom, 3)
    }

    private func navigation(_ page: WorkspacePage, _ title: String, _ symbol: String) -> some View {
        let selected = model.selection == page
        return Button { model.selection = page } label: {
            HStack(spacing: 11) {
                Image(systemName: symbol).font(.system(size: 17, weight: .medium)).frame(width: 21).accessibilityHidden(true)
                Text(title).font(SimsTheme.font(15, weight: selected ? 800 : 700))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 11)
            .frame(maxWidth: .infinity, minHeight: 45, alignment: .leading)
            .background(selected ? SimsTheme.soft : Color.clear, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(selected ? SimsTheme.line : .clear, lineWidth: 1.5))
            .background(RoundedRectangle(cornerRadius: 18).fill(selected ? SimsTheme.edge : .clear).offset(y: 2))
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: 16) {
            HStack(spacing: 7) {
                if macModel.isBusy { ProgressView().controlSize(.small) }
                Text(L("Mac: ", "Mac: ") + macModel.currentModeText)
                    .lineLimit(2).help(macModel.currentModeText)
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 7) {
                if model.isBusy || model.isPlanning { ProgressView().controlSize(.small) }
                Text("PortToIos: " + LT(model.status)).lineLimit(2).help(LT(model.status))
            }.frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(SimsTheme.font(11)).foregroundStyle(SimsTheme.muted)
        .padding(.horizontal, 22).padding(.vertical, 10)
        .background(SimsTheme.surface)
        .overlay(alignment: .top) { Rectangle().fill(SimsTheme.line).frame(height: 1) }
    }
}

private struct ProjectView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            SimsPageHeader(eyebrow: "PortToIos", title: L("Deine Sims. Auch unterwegs.", "Your Sims. On the go."),
                           subtitle: L("Deine Mac-Spieldaten werden zum iOS-Build. Wähle die Installation oder exportiere zunächst nur die Laufzeit.", "Bring your Mac game data into an iOS build. Choose your installation, or export the runtime first."))
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Button(L("Mac-App oder iOS-Build auswählen …", "Choose Mac app or iOS build…"), systemImage: "folder.badge.plus", action: model.chooseSource)
                        .buttonStyle(SimsButtonStyle(primary: true)).disabled(model.isBusy)
                    Spacer(minLength: 0)
                }
                if let source = model.source {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(alignment: .top) {
                            Image(systemName: source.isDeviceIOS ? "ipad.and.iphone" : "desktopcomputer")
                                .font(.system(size: 26)).foregroundStyle(SimsTheme.green).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(source.name).font(SimsTheme.font(23, weight: 800))
                                Text(LT(source.platform)).font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
                            }
                            Spacer()
                            Button(L("Im Finder", "Show in Finder"), action: model.revealSource).buttonStyle(SimsButtonStyle())
                        }
                        HStack(alignment: .top, spacing: 18) {
                            ProjectFact(title: model.isSimsBuild ? L("Spielversion", "Game version") : L("App-Version", "App version"), value: model.displayedVersion)
                            ProjectFact(title: model.isSimsBuild ? L("Basisspiel", "Base game") : L("Dateien", "Files"),
                                        value: model.isSimsBuild ? model.sizeLabel : source.fileCount.formatted())
                            ProjectFact(title: model.isSimsBuild ? L("Packs ausgewählt", "Packs selected") : L("Größe", "Size"),
                                        value: model.isSimsBuild ? model.selectedPackCount.formatted() : model.sizeLabel)
                            ProjectFact(title: model.isSimsBuild ? L("Laufzeit", "Runtime") : L("Signatur", "Signature"),
                                        value: model.isSimsBuild ? model.runtimeVersion : (source.hasSignature ? L("Vorhanden", "Present") : L("Unsigniert", "Unsigned")))
                        }
                        Text((source.url.path as NSString).abbreviatingWithTildeInPath).font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SimsTheme.muted).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }.simsPanel()
                    if let inspection = model.simsSource {
                        if inspection.compatible {
                            SimsNotice(title: L("Port-Profil passt", "Port profile matches"),
                                       message: L("Die Mac-Installation ist für den Aufbau geprüft. Ein erfolgreicher Spielstart auf dem Gerät ist damit noch nicht bestätigt.", "The Mac installation passed the build checks. This does not yet confirm a successful launch on your device."),
                                       symbol: "checkmark.shield")
                            HStack {
                                Button(L("Inhalte auswählen", "Choose content")) { model.selection = .packs }
                                    .buttonStyle(SimsButtonStyle())
                                Button(L("Zum Export", "Go to export")) { model.selection = .export }
                                    .buttonStyle(SimsButtonStyle(primary: true))
                            }
                        }
                        if !inspection.issues.isEmpty {
                            SimsNotice(title: L("Installation prüfen", "Check installation"),
                                       message: inspection.issues.map(LT).joined(separator: "\n"), warning: true)
                        }
                        if model.invalidPackCount > 0 {
                            SimsNotice(title: L("\(model.invalidPackCount) Packs benötigen Aufmerksamkeit", "\(model.invalidPackCount) packs need attention"),
                                       message: L("Die Ordner bleiben unter Inhalte mit ihrem Prüfgrund sichtbar und sind nicht ausgewählt.", "The folders remain visible under Content with their check results and are not selected."),
                                       symbol: "shippingbox", warning: true)
                        }
                    } else if source.isDeviceIOS && source.issues.isEmpty {
                        Button(L("Vorhandenen iOS-Build exportieren", "Export existing iOS build")) { model.selection = .export }
                            .buttonStyle(SimsButtonStyle(primary: true))
                    } else if !source.issues.isEmpty {
                        SimsNotice(title: L("Vor dem Export zu klären", "Resolve before exporting"),
                                   message: source.issues.map(LT).joined(separator: "\n"), warning: true)
                    } else if !model.isBusy {
                        SimsNotice(title: L("Passende Quelle erforderlich", "Compatible source required"),
                                   message: L("Das Port-Profil benötigt die Mac-Spielversion \(model.supportedGameVersion) mit passender Programmdatei. Ein fertiger iOS-Gerätebuild kann direkt exportiert werden.", "The port profile requires Mac game version \(model.supportedGameVersion) with a matching executable. An existing iOS device build can be exported directly."))
                    }
                }
                if model.isSimsWorkflow {
                    RequiredDataNote(version: model.supportedGameVersion)
                    HStack {
                        Button(L("Nur Laufzeit exportieren", "Export runtime only"), systemImage: "arrow.up.doc", action: model.prepareManualExport)
                            .buttonStyle(SimsButtonStyle()).disabled(model.isBusy || model.runtimeProfile == nil)
                        Spacer(minLength: 0)
                        GuideButton(model: model)
                    }
                }
                if let error = model.profileLoadError {
                    SimsNotice(title: L("Portierungsprofil nicht verfügbar", "Port profile unavailable"), message: LT(error), warning: true)
                }
            }.padding(28)
        }
    }
}

private struct PacksView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            SimsPageHeader(eyebrow: L("PortToIos / Inhalte", "PortToIos / Content"), title: L("Deine Sammlung reist mit.", "Bring your collection."),
                           subtitle: L("Wähle Packs für den vollständigen Export. Passende neue Pack-/Delta-Paare werden automatisch geprüft.", "Choose packs for a complete export. Compatible new pack/Delta pairs are checked automatically."))
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Button(L("Pack-Ordner auswählen …", "Choose packs folder…"), systemImage: "folder", action: model.choosePacks)
                        .buttonStyle(SimsButtonStyle()).disabled(!model.canChoosePacks)
                    Spacer(minLength: 0)
                    GuideButton(model: model)
                }
                if let url = model.packsURL {
                    Text((url.path as NSString).abbreviatingWithTildeInPath).font(.system(size: 11, design: .monospaced)).foregroundStyle(SimsTheme.muted)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if model.isSimsBuild {
                    HStack(alignment: .top, spacing: 20) {
                        ProjectFact(title: L("Basisspiel", "Base game"), value: model.byteLabel(model.simsSource?.baseByteCount ?? 0))
                        ProjectFact(title: L("Ausgewählte Packs", "Selected packs"), value: model.byteLabel(model.selectedFullBytes))
                        ProjectFact(title: L("Passende Updates", "Matching updates"), value: model.byteLabel(model.selectedDeltaBytes))
                    }.simsPanel()
                    if model.contentMode == .filesApp {
                        SimsNotice(title: L("Deine Auswahl für später", "Your selection for later"),
                                   message: L("Im Dateien-App-Modus wird kein Pack ins Archiv eingebaut. Die Auswahl hilft dir beim späteren Kopieren und bleibt für den vollständigen Export erhalten.", "Files app mode does not embed any packs in the archive. Your selection helps with copying later and is kept for a complete export."),
                                   symbol: "folder")
                    }
                    if model.invalidPackCount > 0 {
                        SimsNotice(title: L("\(model.invalidPackCount) Packs werden nicht übernommen", "\(model.invalidPackCount) packs cannot be included"),
                                   message: L("Der genaue Grund steht am Ordner. Fehlende Dateien können ergänzt werden; eine andere Spielversion oder nicht unterstützte Pack-ID benötigt ein aktualisiertes Port-Profil.", "Each folder shows the reason. Missing files can be added; a different game version or unsupported pack ID requires an updated port profile."),
                                   symbol: "exclamationmark.triangle", warning: true)
                    }
                    HStack(spacing: 12) {
                        Text(L("\(model.selectedPackCount) von \(model.packRows.count) ausgewählt", "\(model.selectedPackCount) of \(model.packRows.count) selected"))
                            .font(SimsTheme.font(18, weight: 800))
                        if model.isPlanning { ProgressView().controlSize(.small) }
                        Spacer(minLength: 0)
                        Button(L("Alle gültigen", "All valid"), action: model.selectAllValidPacks)
                            .disabled(model.isBusy || model.allValidSelected || model.validPackCount == 0)
                        Button(L("Keine", "None"), action: model.clearPackSelection)
                            .disabled(model.isBusy || model.selectedPackIDs.isEmpty)
                    }
                    HStack(spacing: 9) {
                        Image(systemName: "magnifyingglass").accessibilityHidden(true)
                        TextField(L("Packs suchen", "Search packs"), text: $model.packSearch)
                            .textFieldStyle(.plain).accessibilityLabel(L("Packs suchen", "Search packs"))
                    }.padding(14).background(SimsTheme.surface, in: RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(SimsTheme.line, lineWidth: 1.5))
                    if model.filteredPackRows.isEmpty {
                        Text(model.packRows.isEmpty ? L("Basisspiel ohne zusätzliche Packs.", "Base game without additional packs.") : L("Keine passenden Packs gefunden.", "No matching packs found."))
                            .foregroundStyle(SimsTheme.muted)
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(model.filteredPackRows) { pack in
                                SimsPackRow(pack: pack,
                                            selected: Binding(get: { model.isPackSelected(pack.id) }, set: { model.setPack(pack.id, selected: $0) }),
                                            disabled: model.isBusy, byteLabel: model.byteLabel)
                                if pack.id != model.filteredPackRows.last?.id { Divider().overlay(SimsTheme.line).padding(.leading, 45) }
                            }
                        }.simsPanel(padding: 0)
                    }
                    SimsNotice(title: L("Dateien geprüft, Spieltest separat", "Files checked; gameplay is a separate test"),
                               message: L("Auch automatisch erkannte Packs müssen zu Spielversion \(model.supportedGameVersion) passen. Die Strukturprüfung bestätigt noch keinen erfolgreichen Spieltest auf einem Gerät.", "Automatically discovered packs must also match game version \(model.supportedGameVersion). Structural checks do not confirm successful gameplay on a device."),
                               symbol: "checkmark.shield")
                    Button(L("Zum Export", "Go to export"), systemImage: "arrow.right") { model.selection = .export }
                        .buttonStyle(SimsButtonStyle(primary: true))
                } else if model.source?.isDeviceIOS == true {
                    SimsNotice(title: L("Vorhandener iOS-Build", "Existing iOS build"),
                               message: L("Diese Liste erfasst zusätzliche lokale Packs. Der direkte Export verändert den ausgewählten Build nicht; weitere passende Packs kannst du später über die Dateien-App ergänzen.", "This list inventories additional local packs. Direct export preserves the selected build; you can add compatible packs later through the Files app."))
                    ForEach(model.packs) { pack in
                        HStack {
                            Label(pack.name, systemImage: "shippingbox")
                            Spacer()
                            Text(pack.hasDelta ? L("Delta vorhanden", "Delta present") : L("Delta fehlt", "Delta missing"))
                                .foregroundStyle(SimsTheme.muted)
                        }.simsPanel(padding: 17, radius: 18)
                    }
                } else {
                    SimsNotice(title: L("Wähle deine Mac-Installation", "Choose your Mac installation"),
                               message: L("Danach werden ihre Packs und Delta-Dateien gesucht und geprüft.", "Its packs and Delta files will then be located and checked."), symbol: "desktopcomputer")
                    Button(L("Zum Projekt", "Go to project")) { model.selection = .project }.buttonStyle(SimsButtonStyle())
                }
            }.padding(28)
        }
    }
}

private struct SimsPackRow: View {
    let pack: SimsPackInspection
    @Binding var selected: Bool
    let disabled: Bool
    let byteLabel: (Int64) -> String

    private var origin: String {
        switch pack.origin {
        case .pinned: pack.valid ? L("Mit Profil abgeglichen", "Matched to profile") : L("Profilprüfung fehlgeschlagen", "Profile check failed")
        case .discovered: pack.valid ? L("Automatisch geprüft", "Automatically checked") : L("Automatische Prüfung fehlgeschlagen", "Automatic check failed")
        case .unsupported: L("Nicht unterstützt · Profilupdate nötig", "Unsupported · profile update needed")
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 13) {
            Toggle(pack.name, isOn: $selected).toggleStyle(.checkbox).labelsHidden()
                .accessibilityLabel(L("\(pack.name) übernehmen", "Include \(pack.name)"))
                .disabled(disabled || !pack.valid).padding(.top, 4)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(pack.name).font(SimsTheme.font(17, weight: 800))
                    Spacer(minLength: 8)
                    Text(byteLabel(pack.fullByteCount + pack.deltaByteCount)).font(SimsTheme.font(12)).foregroundStyle(SimsTheme.muted)
                }
                Text(pack.id + " · " + (pack.hasDelta ? L("Delta vorhanden", "Delta present") : L("Delta nicht gefunden", "Delta not found")))
                    .font(SimsTheme.font(12)).foregroundStyle(SimsTheme.muted)
                Label(origin, systemImage: pack.valid ? "checkmark.circle" : "exclamationmark.circle")
                    .font(SimsTheme.font(12, weight: 700)).foregroundStyle(pack.valid ? SimsTheme.green : SimsTheme.warning)
                if !pack.issues.isEmpty {
                    Text(pack.issues.map(LT).joined(separator: " · ")).font(SimsTheme.font(12))
                        .foregroundStyle(SimsTheme.muted).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }.padding(18)
    }
}

private struct FixesView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            SimsPageHeader(eyebrow: L("PortToIos / Laufzeit", "PortToIos / Runtime"), title: L("Der Port gehört dazu.", "The port is part of it."),
                           subtitle: L("Die integrierte Laufzeit bringt die bisherigen Anpassungen und den Inhaltsimport zusammen.", "The bundled runtime combines the existing compatibility work and content import."))
            VStack(alignment: .leading, spacing: 22) {
                if model.runtimeProfile != nil {
                    SimsNotice(title: L("Laufzeit \(model.runtimeVersion) enthalten", "Runtime \(model.runtimeVersion) included"),
                               message: L("Neue Sims-4-Exporte verwenden das Profil für Mac-Spielversion \(model.supportedGameVersion). Ein direkt exportierter iOS-Build behält sein vorhandenes Modul.", "New Sims 4 exports use the profile for Mac game version \(model.supportedGameVersion). A directly exported iOS build retains its existing module."),
                               symbol: "shippingbox")
                } else {
                    SimsNotice(title: L("Portierungsprofil wird benötigt", "Port profile required"),
                               message: model.profileLoadError.map(LT) ?? L("Das mitgelieferte Profil wird geprüft.", "Checking the bundled profile."), warning: true)
                }
                if let version = model.detectedFixVersion {
                    SimsNotice(title: L("Importierter Build: Modul \(version) erkannt", "Imported build: module \(version) detected"),
                               message: L("Die Prüfsumme stimmt mit diesem bekannten Projektstand überein.", "The checksum matches this known project version."),
                               symbol: "checkmark.shield")
                }
                VStack(spacing: 0) {
                    fix("1.28.1", "bolt.shield", L("Start & Laden", "Launch & loading"),
                        L("Bereinigte Bibliotheksverweise aus dem Loader-Fix.", "Cleaned library references from the loader fix."))
                    Divider()
                    fix("1.29", "hand.draw", L("Touch & Eingaben", "Touch & input"),
                        L("Touch, Pencil, Maus und Tastatur; proportionaler Scrollweg und schnelle Wischer.", "Touch, Pencil, mouse and keyboard; proportional scrolling and fast swipes."))
                    Divider()
                    fix("1.30", "scroll", L("Menüs & Scrollen", "Menus & scrolling"),
                        L("Kontextlisten und letzte Scrollstrecke bei verschachtelten Aufrufen.", "Context lists and the final scrolling distance in nested calls."))
                    Divider()
                    fix("1.32", "shippingbox", L("Inhalte & automatische Pack-Erkennung", "Content & automatic pack discovery"),
                        L("Inhalte einbauen oder über Dateien ergänzen. Passende vollständige Pack-/Delta-Paare auch ohne hinterlegten Einzeleintrag prüfen.", "Embed content or add it through Files. Check compatible complete pack/Delta pairs even without a predefined inventory entry."))
                    Divider()
                    fix("1.33", "book", L("Anleitung auf Deutsch und Englisch", "Guide in German and English"),
                        L("Die Anleitung für Spieldaten, zusätzliche Packs, Spielstände und Mods ist auch in der iOS-Laufzeit auf Deutsch und Englisch verfügbar.", "The guide for game data, additional packs, saves and mods is also available in German and English inside the iOS runtime."))
                }.simsPanel(padding: 0)
                SimsNotice(title: L("Der Gerätetest steht separat an", "Device testing is a separate step"),
                           message: L("Build- und Archivprüfungen bestätigen den technischen Aufbau. Signierung und erfolgreicher Start auf deinem iPhone oder iPad sind damit nicht nachgewiesen.", "Build and archive checks confirm the technical structure. They do not establish successful signing or launch on your iPhone or iPad."),
                           symbol: "ipad.and.iphone")
            }.padding(28)
        }
    }

    private func fix(_ version: String, _ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 15) {
            Image(systemName: icon).font(.system(size: 23)).foregroundStyle(SimsTheme.green)
                .frame(width: 34).padding(.top, 2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(title).font(SimsTheme.font(18, weight: 800))
                    Spacer()
                    Text(version).font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
                }
                Text(text).font(SimsTheme.font(14)).foregroundStyle(SimsTheme.muted)
            }
        }.padding(22)
    }
}

private struct ExportView: View {
    @Bindable var model: AppModel
    @Bindable var macModel: MacModesModel

    var body: some View {
        VStack(spacing: 0) {
            SimsPageHeader(eyebrow: L("PortToIos / Export", "PortToIos / Export"), title: L("Bereit zum Mitnehmen.", "Ready to take with you."),
                           subtitle: model.isSimsWorkflow
                           ? L("Wähle, wie deine Mac-Spieldaten auf das iPhone oder iPad kommen.", "Choose how your Mac game data reaches your iPhone or iPad.")
                           : L("Verpacke deinen vorhandenen iOS-Build als unsigniertes Archiv.", "Package your existing iOS build as an unsigned archive."))
            VStack(alignment: .leading, spacing: 22) {
                if model.isSimsWorkflow {
                    LocalDisplayNameEditor(model: macModel)
                    HStack(alignment: .top, spacing: 14) {
                        ExportModeChoice(title: L("Über die Dateien-App", "Through the Files app"),
                                         detail: L("Kleine Laufzeit ohne Spieldaten. Deine Mac-Spieldaten später kopieren.", "Small runtime without game data. Copy your Mac game data later."),
                                         symbol: "folder", selected: model.contentMode == .filesApp, disabled: model.isBusy) { model.setContentMode(.filesApp) }
                        ExportModeChoice(title: L("Inhalte ins IPA einbauen", "Include content in the IPA"),
                                         detail: L("Basisspiel und ausgewählte Packs direkt mit der App verpacken.", "Package the base game and selected packs with the app."),
                                         symbol: "archivebox", selected: model.contentMode == .embedded, disabled: model.isBusy) { model.setContentMode(.embedded) }
                    }
                    if model.contentMode == .filesApp { RequiredDataNote(version: model.supportedGameVersion) }
                }
                VStack(alignment: .leading, spacing: 21) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.source?.name ?? L("Sims 4 · iOS-Laufzeit", "Sims 4 · iOS runtime")).font(SimsTheme.font(23, weight: 800))
                            Text(model.isSimsWorkflow
                                 ? L("Spiel \(model.supportedGameVersion) · Laufzeit \(model.runtimeVersion)", "Game \(model.supportedGameVersion) · runtime \(model.runtimeVersion)")
                                 : L("Vorhandener Gerätebuild", "Existing device build"))
                                .font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "ipad.and.iphone").font(.system(size: 28)).foregroundStyle(SimsTheme.green).accessibilityHidden(true)
                    }
                    if model.isSimsWorkflow {
                        Divider()
                        if model.contentMode == .embedded {
                            HStack(alignment: .top, spacing: 20) {
                                ProjectFact(title: L("Basisspiel", "Base game"), value: model.byteLabel(model.simsSource?.baseByteCount ?? 0))
                                ProjectFact(title: L("\(model.selectedPackCount) Packs + Delta", "\(model.selectedPackCount) packs + Delta"), value: model.byteLabel(model.selectedPackBytes))
                                ProjectFact(title: L("Spieldaten gesamt", "Total game data"), value: model.byteLabel(model.plannedContentBytes))
                            }
                            Button(model.simsSource == nil ? L("Mac-Installation auswählen …", "Choose Mac installation…") : L("Pack-Auswahl ändern", "Change pack selection")) {
                                if model.simsSource == nil { model.chooseSource() } else { model.selection = .packs }
                            }.buttonStyle(SimsButtonStyle()).disabled(model.isBusy)
                        } else {
                            HStack(alignment: .top, spacing: 20) {
                                ProjectFact(title: L("Im Archiv", "In the archive"), value: L("Nur iOS-Laufzeit", "iOS runtime only"))
                                ProjectFact(title: L("Anschließend nötig", "Required afterwards"), value: L("Deine Mac-Spieldaten", "Your Mac game data"))
                            }
                            GuideButton(model: model)
                        }
                        if model.isPlanning {
                            HStack { ProgressView().controlSize(.small); Text(L("Auswahl wird geprüft …", "Checking selection…")) }
                        }
                        if let plan = model.simsPlan {
                            VStack(alignment: .leading, spacing: 5) {
                                Label(L("Am Ziel mindestens \(model.byteLabel(plan.minimumFreeBytes)) frei", "At least \(model.byteLabel(plan.minimumFreeBytes)) free at the destination"), systemImage: "externaldrive")
                                    .font(SimsTheme.font(14, weight: 700))
                                if plan.fullCopyFreeBytes > plan.minimumFreeBytes {
                                    Text(L("Je nach Zielvolume bis zu \(model.byteLabel(plan.fullCopyFreeBytes)). Der Speicherplatz wird vor dem Export geprüft.", "Up to \(model.byteLabel(plan.fullCopyFreeBytes)), depending on the destination volume. Storage is checked before exporting."))
                                        .font(SimsTheme.font(12)).foregroundStyle(SimsTheme.muted)
                                }
                            }
                        }
                    }
                    Divider()
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L("Dateiformat", "Archive format")).font(SimsTheme.font(16, weight: 800))
                            Text(L("Gleicher Inhalt unter Payload.", "Same contents under Payload.")).font(SimsTheme.font(12)).foregroundStyle(SimsTheme.muted)
                        }
                        Spacer()
                        Picker(L("Dateiformat", "Archive format"), selection: $model.exportFormat) {
                            Text("ZIP").tag("zip")
                            Text("IPA").tag("ipa")
                        }.pickerStyle(.segmented).labelsHidden().frame(width: 160).disabled(model.isBusy)
                    }
                    Text(L("Der Export ist unsigniert. Signiere und installiere ihn anschließend mit deinem eigenen Verfahren. ZIP verhindert das sofortige Öffnen in einer Installations-App.", "The export is unsigned. Sign and install it afterwards using your own workflow. ZIP avoids opening an installation app immediately."))
                        .font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
                    ViewThatFits(in: .horizontal) {
                        exportActions
                        VStack(alignment: .leading, spacing: 12) {
                            exportButton
                            secondaryActions
                        }
                    }
                }.simsPanel()
                if model.contentMode == .embedded && model.isSimsWorkflow && model.simsSource == nil {
                    SimsNotice(title: L("Eine passende Mac-Installation ist nötig", "A compatible Mac installation is required"),
                               message: L("Wähle unter Projekt deine Sims-4-Mac-App der Version \(model.supportedGameVersion). Die Prüfung zeigt, ob die Dateien zum Port-Profil passen.", "Choose your Sims 4 Mac app, version \(model.supportedGameVersion), under Project. Inspection checks whether its files match the port profile."),
                               symbol: "desktopcomputer")
                }
                if let source = model.source, !model.isSimsBuild, !source.issues.isEmpty {
                    SimsNotice(title: L("Quelle prüfen", "Check source"), message: source.issues.map(LT).joined(separator: "\n"), warning: true)
                }
                ManualImportFooter(model: model)
                if model.isBusy || !model.activity.isEmpty {
                    VStack(alignment: .leading, spacing: 13) {
                        HStack {
                            Text(model.isBusy && model.status == "Datenübernahme" ? L("Datenübernahme", "Copying game data") :
                                 (model.isBusy ? LT(model.status) : L("Buildverlauf", "Build activity")))
                                .font(SimsTheme.font(17, weight: 800))
                            Spacer()
                            if model.lastExport != nil {
                                Label(L("Archiv geprüft", "Archive checked"), systemImage: "checkmark.circle")
                                    .font(SimsTheme.font(12)).foregroundStyle(SimsTheme.green)
                            }
                        }
                        if model.isBusy {
                            if model.status == "Datenübernahme", let completed = model.exportCompletedBytes,
                               let total = model.exportTotalBytes, total > 0 {
                                let shown = min(max(completed, 0), total)
                                let percent = Int(Double(shown) * 100 / Double(total))
                                ProgressView(value: Double(shown), total: Double(total))
                                    .progressViewStyle(.linear)
                                    .tint(SimsTheme.green)
                                    .accessibilityLabel(L("Datenübernahme", "Copying game data"))
                                    .accessibilityValue("\(percent) % · \(model.byteLabel(shown)) / \(model.byteLabel(total))")
                                Text("\(percent) % · \(model.byteLabel(shown)) " + L("von", "of") + " \(model.byteLabel(total))")
                                    .font(SimsTheme.font(12)).foregroundStyle(SimsTheme.muted)
                                if let detail = model.exportDetail {
                                    Text(LT(detail)).font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(SimsTheme.muted)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .accessibilityLabel(L("Aktuelle Datei", "Current file") + ": " + detail)
                                }
                            } else {
                                ProgressView().progressViewStyle(.linear).tint(SimsTheme.green)
                                    .accessibilityLabel(L("Vorgang läuft", "Operation in progress"))
                                if model.status == "Verpacken", let bytes = model.exportCompletedBytes {
                                    Text("\(model.byteLabel(bytes)) " + L("ins Archiv geschrieben", "written to archive"))
                                        .font(SimsTheme.font(12)).foregroundStyle(SimsTheme.muted)
                                }
                            }
                        }
                        Text(model.activity.map(LT).joined(separator: "\n")).font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SimsTheme.muted).lineSpacing(5).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.simsPanel()
                }
            }.padding(28)
        }
    }

    private var exportActions: some View {
        HStack(spacing: 12) { exportButton; secondaryActions; Spacer(minLength: 0) }
    }
    private var exportButton: some View {
        Button(model.isSimsWorkflow ? L("iOS-App erstellen", "Create iOS app") : L("Unsigniert exportieren", "Export unsigned"),
               systemImage: "arrow.up.doc", action: model.exportApp)
            .buttonStyle(SimsButtonStyle(primary: true)).disabled(!model.canExport)
    }
    private var secondaryActions: some View {
        HStack(spacing: 12) {
            if model.isBusy {
                Button(model.isCancelling ? L("Wird abgebrochen …", "Cancelling…") : L("Abbrechen", "Cancel"), action: model.cancelOperation)
                    .buttonStyle(SimsButtonStyle()).disabled(!model.canCancel)
            }
            if model.lastExport != nil {
                Button(L("Im Finder", "Show in Finder"), systemImage: "folder", action: model.revealExport).buttonStyle(SimsButtonStyle())
            }
        }
    }
}

private struct ExportModeChoice: View {
    let title: String
    let detail: String
    let symbol: String
    let selected: Bool
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: symbol).font(.system(size: 22, weight: .medium))
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.system(size: 18))
                }.foregroundStyle(SimsTheme.green).accessibilityHidden(true)
                Text(title).font(SimsTheme.font(19, weight: 800)).foregroundStyle(SimsTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail).font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 133, alignment: .topLeading).padding(20)
            .background(selected ? SimsTheme.soft : SimsTheme.surface, in: RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(selected ? SimsTheme.green : SimsTheme.line, lineWidth: 2))
            .background(RoundedRectangle(cornerRadius: 24).fill(selected ? SimsTheme.green : SimsTheme.edge).offset(y: 2))
            .contentShape(RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(.plain).disabled(disabled)
        .accessibilityElement(children: .ignore).accessibilityLabel(title)
        .accessibilityValue(selected ? L("Ausgewählt", "Selected") : L("Nicht ausgewählt", "Not selected"))
        .accessibilityHint(detail).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct RequiredDataNote: View {
    let version: String
    var body: some View {
        SimsNotice(title: L("Deine Mac-Spieldaten werden in beiden Varianten benötigt", "Both options require your Mac game data"),
                   message: L("Beim reinen Laufzeit-Export entfällt nur die Ordnerauswahl. Zum Spielen brauchst du die vollständigen Data-Dateien deiner kompatiblen Mac-Installation (\(version)). Gewünschte Packs benötigen ihren vollständigen Ordner und die passenden Delta-Dateien.", "Only the folder selection is optional for a runtime-only export. To play, you need the complete Data files from your compatible Mac installation (\(version)). Any packs you want also need their complete folders and matching Delta files."),
                   symbol: "desktopcomputer")
    }
}

private struct GuideButton: View {
    @Bindable var model: AppModel
    var body: some View {
        Button(L("Dateien-App-Anleitung", "Files app guide"), systemImage: "book") { model.showFileGuide = true }
            .buttonStyle(SimsButtonStyle())
    }
}

private struct ManualImportFooter: View {
    @Bindable var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            SimsNotice(title: L("Weitere Inhalte auch später hinzufügen", "Add more content later"),
                       message: L("Auch bei einem vollständigen IPA kannst du weitere kompatible Pack-/Delta-Paare über die Dateien-App ergänzen. Bereits eingebaute Packs bleiben erhalten.", "Even with a complete IPA, you can add more compatible pack/Delta pairs through the Files app. Embedded packs remain in place."),
                       symbol: "folder.badge.plus")
            GuideButton(model: model)
        }
    }
}

private struct ProjectFact: View {
    let title: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(SimsTheme.font(12)).foregroundStyle(SimsTheme.muted)
            Text(LT(value)).font(SimsTheme.font(17, weight: 800)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
}

private struct FileTransferGuide: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("Deine Spieldaten hinzufügen", "Add your game data")).font(SimsTheme.font(25, weight: 800))
                Spacer()
                Button(L("Fertig", "Done")) { dismiss() }.buttonStyle(SimsButtonStyle()).keyboardShortcut(.defaultAction)
            }.padding(24)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    RequiredDataNote(version: model.supportedGameVersion)
                    guideStep("1", L("Signieren, installieren, einmal öffnen", "Sign, install, open once"),
                              L("Signiere und installiere dein IPA. Öffne das Spiel einmal, damit sein Ordner sichtbar wird. Öffne anschließend die Dateien-App auf dem Gerät.", "Sign and install your IPA. Open the game once to make its folder visible, then open the Files app on the device."))
                    path(L("Ziel auf dem Gerät", "Destination on the device"), "Auf meinem iPhone/iPad → The Sims 4",
                         english: "On My iPhone/iPad → The Sims 4")
                    guideStep("2", L("Basisspiel kopieren", "Copy the base game"),
                              L("Öffne am Mac per Rechtsklick auf die Sims-4-App „Paketinhalt zeigen“. Kopiere ihren vollständigen Data-Ordner direkt in den App-Ordner auf dem Gerät. Beim vollständigen IPA ist dieser Schritt bereits eingebaut.", "On your Mac, right-click the Sims 4 app and choose Show Package Contents. Copy its complete Data folder into the app's folder on the device. A complete IPA already includes this step."))
                    path(L("Vom Mac → in den App-Ordner", "From Mac → app folder"), "The Sims 4.app/Contents/Data → Data")
                    guideStep("3", L("Packs mit passenden Updates ergänzen", "Add packs with matching updates"),
                              L("Kopiere für jedes gewünschte Pack den vollständigen Pack-Ordner und den passenden Delta-Ordner. Die Pack-ID muss gleich sein, beispielsweise EP01. Neue passende Paare werden automatisch erkannt.", "For each pack you want, copy its complete pack folder and matching Delta folder. The pack ID must match, for example EP01. Compatible new pairs are discovered automatically."))
                    path(L("Pack-Ordner neben der Mac-App → Ziel", "Packs folder next to the Mac app → destination"),
                         "The Sims 4 Packs/EP01 → The Sims 4 Packs/EP01")
                    path(L("Update aus der Mac-App → Ziel", "Update from the Mac app → destination"),
                         "The Sims 4.app/Contents/Delta/EP01 → Delta/EP01")
                    SimsNotice(title: L("Spielversion \(model.supportedGameVersion)", "Game version \(model.supportedGameVersion)"),
                               message: L("Pack und Delta müssen zueinander und zu dieser Spielversion passen. Eine neuere Spielversion oder unbekannte Pack-ID erfordert ein aktualisiertes Port-Profil. Spätere Kopien ersetzen keine bereits eingebauten Packs.", "The pack and Delta must match each other and this game version. A newer game version or unknown pack ID requires an updated port profile. Later copies do not replace embedded packs."))
                    guideStep("4", L("Spielstände und Mods getrennt ablegen", "Store saves and mods separately"),
                              L("Kopiere gewünschte Dateien, ohne bestehende Spielstände zu überschreiben. Electronic Arts/Die Sims 4 wird als deutscher Alias ebenfalls unterstützt.", "Copy the files you want without overwriting existing saves. The German alias Electronic Arts/Die Sims 4 is also supported."))
                    path(L("Spielstände", "Saves"), "Electronic Arts/The Sims 4/saves")
                    path("Mods", "Electronic Arts/The Sims 4/Mods")
                    guideStep("5", L("Kopie abschließen und neu starten", "Finish copying and restart"),
                              L("Warte, bis alle Kopiervorgänge fertig sind. Schließe das Spiel vollständig und starte es erneut. Diese Anleitung bleibt auch bei einem vollständigen IPA für zusätzliche Inhalte verfügbar.", "Wait for all copies to finish. Fully close the game and reopen it. This guide remains available for additional content even with a complete IPA."))
                }.padding(24)
            }
        }
        .frame(width: 720, height: 640)
        .foregroundStyle(SimsTheme.ink).background(SimsTheme.background)
    }

    private func guideStep(_ number: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 13) {
            Text(number).font(SimsTheme.font(16, weight: 800)).foregroundStyle(SimsTheme.green)
                .frame(width: 31, height: 31).background(SimsTheme.soft, in: Circle()).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(SimsTheme.font(19, weight: 800)).accessibilityAddTraits(.isHeader)
                Text(text).font(SimsTheme.font(14)).foregroundStyle(SimsTheme.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func path(_ title: String, _ path: String, english: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(SimsTheme.font(12, weight: 700)).foregroundStyle(SimsTheme.muted)
            Text(english.map { L(path, $0) } ?? path).font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.simsPanel(padding: 15, radius: 18).accessibilityElement(children: .combine)
    }
}

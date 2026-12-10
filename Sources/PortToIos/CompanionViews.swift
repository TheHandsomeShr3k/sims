import AppKit
import PortCore
import SwiftUI

struct CompanionView: View {
    @Bindable var model: CompanionModel
    @Bindable var macModel: MacModesModel
    let page: WorkspacePage
    @State private var restoreSelection: SaveSnapshot?
    @State private var confirmCleanup = false
    @State private var transferDirection: Bool?
    @State private var confirmRepair = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SimsPageHeader(eyebrow: "DEIN SIMS-ZUHAUSE", title: title, subtitle: subtitle)
            if let error = model.error { SimsNotice(title: L("Bitte prüfen", "Please check"), message: error, warning: true) }
            if model.busy {
                VStack(alignment: .leading) {
                    ProgressView(value: model.progress)
                    Text(model.status)
                }.simsPanel()
            } else if !model.status.isEmpty { Text(model.status).foregroundStyle(SimsTheme.muted).textSelection(.enabled) }
            Group {
                switch page {
                case .saves: saves
                case .devices: device
                case .controls: controls
                case .storage: storage
                default: repair
                }
            }.disabled(!model.canWork)
        }.padding(28)
        .buttonStyle(SimsButtonStyle())
        .confirmationDialog(L("Aktuelle Mac-Spielstände ersetzen?", "Replace current Mac saves?"), isPresented: Binding(get: { restoreSelection != nil }, set: { if !$0 { restoreSelection = nil } }), titleVisibility: .visible) {
            Button(L("Sichern und wiederherstellen", "Back up and restore")) { if let value = restoreSelection { model.restore(value) }; restoreSelection = nil }
        } message: { Text(L("Der aktuelle Ordner wird vorher vollständig gesichert.", "The current folder will be backed up first.")) }
        .confirmationDialog(L("Ausgewählte Dateien endgültig löschen?", "Permanently delete selected files?"), isPresented: $confirmCleanup, titleVisibility: .visible) {
            Button(L("Auswahl löschen", "Delete selection"), role: .destructive) { model.cleanup() }
        } message: { Text(L("Die angezeigten Pfade werden gelöscht. Die neueste Sicherung bleibt erhalten.", "The displayed paths will be deleted. The newest backup is retained.")) }
        .confirmationDialog(L("Ausgewählte Spielstände übertragen?", "Transfer selected saves?"), isPresented: Binding(get: { transferDirection != nil }, set: { if !$0 { transferDirection = nil } }), titleVisibility: .visible) {
            Button(transferDirection == true ? L("Mac → Gerät", "Mac → device") : L("Gerät → Mac", "Device → Mac")) {
                if let direction = transferDirection { model.transfer(toDevice: direction) }; transferDirection = nil
            }
        } message: { Text(L("Gleichnamige Spielstände werden nach einer Sicherung ersetzt. Ältere Stände können neuere überschreiben; prüfe die Vorschau.", "Matching saves are replaced after a backup. Older saves can overwrite newer ones; check the preview.")) }
        .confirmationDialog(L("Offline-Katalog neu vorbereiten und anwenden?", "Rebuild and apply the offline catalogue?"), isPresented: $confirmRepair, titleVisibility: .visible) {
            Button(L("Katalog reparieren", "Repair catalogue")) { macModel.repairCatalogue() }
        }
    }
    private var title: String {
        switch page {
        case .saves: L("Deine Spielstände", "Your saves")
        case .devices: L("Deine Geräte", "Your devices")
        case .controls: L("So spielt es sich gut", "Make it feel right")
        case .storage: L("Platz für Neues", "Room for more")
        default: L("Gezielt reparieren", "Repair what needs it")
        }
    }
    private var subtitle: String {
        switch page {
        case .saves: L("Sichern, vergleichen und zwischen Mac und iPhone oder iPad mitnehmen.", "Back up, compare and move between Mac and iPhone or iPad.")
        case .devices: L("Verbindung und Laufzeit auf einen Blick. Das Spiel bleibt geschlossen.", "Connection and runtime at a glance. No game launch required.")
        case .controls: L("Bildschirm und Touch vor dem Export einstellen – oder an dein Gerät senden.", "Set display and touch preferences before export, or send them to your device.")
        case .storage: L("Du entscheidest, welche alten Dateien gehen dürfen.", "You choose which old files can go.")
        default: L("Erst prüfen, dann nur den betroffenen Bereich wiederherstellen.", "Check first, then restore the affected area.")
        }
    }
    private var saves: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 12) {
                Label(L("Mac-Spielstände", "Mac saves"), systemImage: "folder")
                Text(model.savePath).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                HStack {
                    Button(L("Ordner wählen", "Choose folder"), action: model.chooseSaves)
                    Button(L("Aktualisieren", "Refresh"), action: model.refreshSaves)
                    Button(L("Jetzt sichern", "Back up now"), action: model.backupNow)
                }
                Text(L("Automatische Sicherung vor Moduswechseln und Updates durch sims. Externe EA-Updates können nicht vorab abgefangen werden.", "Automatic backup before mode changes and updates managed by sims. External EA updates cannot be intercepted."))
                    .font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
            }.simsPanel()
            devicePicker
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(L("Übertragung", "Transfer")).font(SimsTheme.font(22, weight: 800))
                    Spacer()
                    Button(L("Spielstände vergleichen", "Compare saves"), action: model.compare).disabled(model.deviceID.isEmpty)
                }
                if model.comparedDeviceID != nil && model.slotNames.isEmpty { Text(L("Auf beiden Seiten sind noch keine gespeicherten Haushalte vorhanden.", "Neither side has saved households yet.")) }
                ForEach(model.slotNames, id: \.self) { name in
                    HStack {
                        Toggle(isOn: Binding(get: { model.selectedSlots.contains(name) }, set: { if $0 { model.selectedSlots.insert(name) } else { model.selectedSlots.remove(name) } })) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(name).font(.system(.body, design: .monospaced))
                                Text(model.comparison(name)).foregroundStyle(SimsTheme.green)
                                Text("Mac: " + timestamp(model.localRecords, name) + " · " + L("Gerät: ", "Device: ") + timestamp(model.remoteRecords, name))
                                    .font(SimsTheme.font(12)).foregroundStyle(SimsTheme.muted)
                            }
                        }.toggleStyle(.checkbox)
                    }.padding(.vertical, 6)
                }
                HStack {
                    Button(L("Mac → Gerät", "Mac → device")) { transferDirection = true }.disabled(!model.canTransfer || !model.canConfigureDevice)
                    Button(L("Gerät → Mac", "Device → Mac")) { transferDirection = false }.disabled(!model.canTransfer)
                }
                Text(L("Geräte-Import ab Laufzeit 1.38. Übernommene Spielstände werden beim nächsten Start bestätigt.", "Device import requires runtime 1.38. Imported saves are confirmed at the next launch.")).font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
            }.simsPanel()
            VStack(alignment: .leading, spacing: 12) {
                Text(L("Sicherungen", "Backups")).font(SimsTheme.font(22, weight: 800))
                Text(L("Wiederherstellen ersetzt den gewählten Mac-Spielstandordner vollständig. Zum Gerät anschließend die gewünschten Haushalte übertragen.", "Restore replaces the chosen Mac save folder completely. Transfer selected households to your device afterwards."))
                    .font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
                ForEach(model.snapshots) { snapshot in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(snapshot.date.formatted())
                            Text(snapshot.reason + " · " + CompanionModel.bytes(snapshot.records.reduce(0) { $0 + $1.bytes })).font(SimsTheme.font(12)).foregroundStyle(SimsTheme.muted)
                        }
                        Spacer()
                        Button(L("Wiederherstellen", "Restore")) { restoreSelection = snapshot }
                    }
                }
                if model.snapshots.isEmpty { Text(L("Noch keine Sicherungen geladen.", "No backups loaded yet.")) }
            }.simsPanel()
        }
    }
    private func timestamp(_ records: [SaveRecord], _ path: String) -> String {
        records.first { $0.path == path }.map { Date(timeIntervalSince1970: $0.modified).formatted() } ?? "—"
    }
    private var devicePicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker(L("Gerät", "Device"), selection: $model.deviceID) {
                    Text(L("Gerät auswählen", "Select device")).tag("")
                    ForEach(model.devices.filter(\.connected)) { device in Text(device.name).tag(device.id) }
                }.onChange(of: model.deviceID) { _, _ in if !model.busy { model.selectDevice() } }
                Button(L("Geräte suchen", "Find devices"), action: model.refreshDevices)
            }
            Text(L("Xcode, ein vertrautes Gerät und Entwicklermodus sind erforderlich.", "Requires Xcode, a trusted device and Developer Mode.")).font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
        }.simsPanel()
    }
    private var device: some View {
        VStack(alignment: .leading, spacing: 20) {
            devicePicker
            VStack(alignment: .leading, spacing: 16) {
                LabeledContent(L("Installierte Laufzeit", "Installed runtime"), value: model.runtime ?? L("Nicht ermittelt", "Unavailable"))
                LabeledContent(L("Freier Gerätespeicher", "Available device storage"), value: model.receipt.map { CompanionModel.bytes($0.freeBytes) } ?? L("Nach erstem Start von 1.38 verfügbar", "Available after first launch of 1.38"))
                if let receipt = model.receipt { LabeledContent(L("Gerätemessung vom", "Device measurement from"), value: Date(timeIntervalSince1970: receipt.date).formatted()) }
                LabeledContent(L("Letzte erfolgreiche Übertragung", "Last successful transfer"), value: model.lastTransfer)
                if let pending = model.pendingTransfer { LabeledContent(L("Wartet auf Spielstart", "Waiting for game launch"), value: pending) }
                if let outcome = model.receipt?.outcome, outcome != "applied" && outcome != "none" { Text(L("Letzter Import: ", "Last import: ") + outcome).foregroundStyle(.orange) }
            }.simsPanel()
            ForEach(model.devices.filter { !$0.connected }) { device in
                Label(device.name + L(" · nicht verbunden", " · disconnected"), systemImage: device.kind == "iPad" ? "ipad" : "iphone").foregroundStyle(SimsTheme.muted)
            }
        }
    }
    private var controls: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 16) {
                Text(L("Bildschirm", "Display")).font(SimsTheme.font(22, weight: 800))
                sizePicker("iPhone", value: $model.preferences.phoneSize)
                sizePicker("iPad · 11 / 13 Zoll", value: $model.preferences.padSize)
                Text(L("Automatisch nutzt die logische Bildschirmgröße. Größere Bedienelemente können weniger Inhalt anzeigen.", "Automatic uses logical display dimensions. Larger controls can show less content.")).font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
                Button(L("Automatische Skalierung zurücksetzen", "Reset automatic scaling")) { model.savePreferences(resetDisplay: true) }
            }.simsPanel()
            VStack(alignment: .leading, spacing: 16) {
                Text("Touch").font(SimsTheme.font(22, weight: 800))
                slider(L("Scroll-Empfindlichkeit", "Scroll sensitivity"), value: $model.preferences.sensitivity, range: 0.25...3)
                slider(L("Zoom", "Zoom"), value: $model.preferences.zoom, range: 0.25...3)
                slider(L("Kameradrehung", "Camera rotation"), value: $model.preferences.rotation, range: 0.25...3)
                Toggle(L("Langes Drücken für Rechtsklick", "Long press for right click"), isOn: $model.preferences.rightClick)
                slider(L("Haltedauer (Sekunden)", "Hold duration (seconds)"), value: $model.preferences.holdSeconds, range: 0.3...1.5)
                    .disabled(!model.preferences.rightClick)
                Button(L("Touch zurücksetzen", "Reset touch")) { model.savePreferences(resetTouch: true) }
            }.simsPanel()
            HStack {
                Button(L("Für Exporte speichern", "Save for exports")) { model.savePreferences() }.buttonStyle(SimsButtonStyle(primary: true))
                Button(L("An Gerät senden", "Send to device"), action: model.sendPreferences).disabled(model.preferencesDirty || !model.preferencesReady || !model.canConfigureDevice)
            }
            devicePicker
        }
    }
    private func sizePicker(_ title: String, value: Binding<Double>) -> some View {
        Picker(title, selection: value) {
            Text(L("Automatisch", "Automatic")).tag(0.0)
            Text("75 %").tag(0.75); Text("90 %").tag(0.9); Text("100 %").tag(1.0); Text("110 %").tag(1.1); Text("120 %").tag(1.2)
        }
    }
    private func slider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading) {
            HStack { Text(label); Spacer(); Text(value.wrappedValue.formatted(.number.precision(.fractionLength(2)))).monospacedDigit() }
            Slider(value: value, in: range, step: 0.05).accessibilityLabel(label)
        }
    }
    private var storage: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                if let free = model.freeBytes { Text(CompanionModel.bytes(free) + L(" frei", " available")).font(SimsTheme.font(28, weight: 800)) }
                Spacer(); Button(L("Prüfen", "Scan"), action: model.scanStorage)
                Button(L("Alten Export hinzufügen", "Add old export"), action: model.addOldExport)
            }
            VStack(alignment: .leading, spacing: 14) {
                ForEach(model.artifacts) { item in
                    Toggle(isOn: Binding(get: { model.selectedArtifacts.contains(item.id) }, set: { if $0 { model.selectedArtifacts.insert(item.id) } else { model.selectedArtifacts.remove(item.id) } })) {
                        VStack(alignment: .leading) {
                            Text(item.kind + " · " + CompanionModel.bytes(item.bytes))
                            Text(item.path).font(.system(.caption, design: .monospaced)).foregroundStyle(SimsTheme.muted).textSelection(.enabled)
                        }
                    }.toggleStyle(.checkbox)
                }
                if model.artifacts.isEmpty { Text(L("Keine entbehrlichen Dateien gefunden oder noch nicht geprüft.", "No disposable files found, or not scanned yet.")) }
            }.simsPanel()
            Button(L("Auswahl löschen …", "Delete selection…"), role: .destructive) { confirmCleanup = true }.disabled(model.selectedArtifacts.isEmpty)
        }
    }
    private var repair: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 12) {
                Text(L("Offline-Bilder & Beschreibungen · Mac", "Offline artwork & descriptions · Mac")).font(SimsTheme.font(20, weight: 800))
                Text(L("Prüft die aktive Installation. Die Reparatur baut den geprüften Offline-Katalog mit deinem gespeicherten Profilnamen erneut auf.", "Checks the active installation. Repair rebuilds the verified offline catalogue using your saved profile name."))
                HStack {
                    Button(L("Installation prüfen", "Check installation"), action: macModel.validateInstallation).disabled(!macModel.canRefresh)
                    Button(L("Katalog reparieren …", "Repair catalogue…")) { confirmRepair = true }.disabled(!macModel.canRepairCatalogue)
                }
                Text(macModel.outcome).foregroundStyle(SimsTheme.muted)
                if !macModel.diagnostic.isEmpty { Text(macModel.diagnostic).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                Text(L("Für iOS-Inhalte werden fehlende Spieldateien weiterhin beim Start konkret gemeldet; sie müssen aus der passenden Installation erneut übertragen werden.", "Missing iOS content files are still identified at launch and must be transferred again from the matching installation.")).font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
            }.simsPanel()
            VStack(alignment: .leading, spacing: 12) {
                Text(L("Bildschirm & Touch", "Display & touch")).font(SimsTheme.font(20, weight: 800))
                Text(L("Gezielt zurücksetzen, dann unter „Bildschirm & Touch“ an das Gerät senden. Andere Spieleinstellungen bleiben erhalten.", "Reset individually, then send to your device under Display & Touch. Other game settings are preserved."))
                HStack {
                    Button(L("Skalierung zurücksetzen", "Reset scaling")) { model.savePreferences(resetDisplay: true) }
                    Button(L("Touch zurücksetzen", "Reset touch")) { model.savePreferences(resetTouch: true) }
                }
            }.simsPanel()
        }
    }
}

import SwiftUI

struct GitHubUpdatesView: View {
    @Bindable var model: GitHubUpdatesModel
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SimsPageHeader(eyebrow: L("IMMER ZUSAMMEN", "ALWAYS TOGETHER"), title: L("Alles auf dem neuesten Stand.", "Everything up to date."), subtitle: L("Eine Quelle für sims., Werkzeuge, Laufzeit, Profile und Fixes.", "One source for sims., tools, runtime, profiles and fixes."))
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Image(systemName: model.isBusy ? "arrow.triangle.2.circlepath" : model.staged != nil ? "checkmark.shield" : "shippingbox").font(.title2)
                        Text(model.statusTitle).font(SimsTheme.font(22, weight: 700))
                        Spacer()
                        if model.isBusy { ProgressView().controlSize(.small) }
                        Text("v\(model.currentVersion)").font(SimsTheme.font(14)).foregroundStyle(SimsTheme.muted)
                    }
                    Text(model.statusDetail).font(SimsTheme.font(16)).foregroundStyle(SimsTheme.muted).fixedSize(horizontal: false, vertical: true)
                    if let version = model.availableVersion {
                        Text(L("Verfügbar: \(version)", "Available: \(version)")).font(SimsTheme.font(16, weight: 700))
                    }
                    HStack(spacing: 12) {
                        if model.staged != nil {
                            Button(L("Neu starten & aktualisieren", "Restart and update")) { model.restartToInstall() }
                                .buttonStyle(SimsButtonStyle(primary: true)).disabled(model.isBusy || model.operationBusy)
                            Button(L("Paket anzeigen", "Show package")) { model.revealDownload() }.buttonStyle(SimsButtonStyle())
                            if model.phase == .failed { Button(L("Neu laden", "Download again")) { model.discardPreparedUpdate() }.buttonStyle(SimsButtonStyle()) }
                        } else {
                            Button(L("Jetzt prüfen", "Check now")) { model.checkNow() }.buttonStyle(SimsButtonStyle(primary: true)).disabled(!model.isConfigured || model.isBusy)
                            if model.phase == .available { Button(L("Update laden", "Download update")) { model.downloadAvailable() }.buttonStyle(SimsButtonStyle()) }
                        }
                        if model.isBusy { Button(L("Abbrechen", "Cancel")) { model.cancel() }.buttonStyle(SimsButtonStyle()) }
                        if model.candidate != nil { Button(L("Release öffnen", "Open release")) { model.openRelease() }.buttonStyle(SimsButtonStyle()) }
                    }
                    if let date = model.lastChecked {
                        Text(L("Zuletzt geprüft: ", "Last checked: ") + date.formatted(date: .abbreviated, time: .shortened)).font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
                    }
                }.simsPanel()
                VStack(alignment: .leading, spacing: 14) {
                    Text(L("Deine Update-Quelle", "Your update source")).font(SimsTheme.font(20, weight: 700))
                    Text(L("Öffentliches GitHub-Repository", "Public GitHub repository")).font(SimsTheme.font(14)).foregroundStyle(SimsTheme.muted)
                    HStack(spacing: 12) {
                        TextField("https://github.com/owner/repo", text: $model.repositoryInput).textFieldStyle(.roundedBorder).disabled(model.isBusy)
                            .accessibilityLabel(L("GitHub-Repository für Updates", "GitHub repository for updates"))
                        Button(L("Quelle speichern", "Save source")) { model.saveRepository() }.buttonStyle(SimsButtonStyle()).disabled(model.isBusy)
                    }
                    Text(L("Aktuell: ", "Current: ") + model.repositoryLabel).font(SimsTheme.font(13)).foregroundStyle(SimsTheme.muted)
                    Text(L("Keine Anmeldung, E-Mail oder API-Schlüssel. Private Repositories werden hier nicht verwendet. Mit leerer Adresse lässt sich die Quelle entfernen.", "No sign-in, email or API keys. Private repositories are not used here. Clear the address to disconnect the source.")).font(SimsTheme.font(14)).foregroundStyle(SimsTheme.muted)
                }.simsPanel()
                VStack(alignment: .leading, spacing: 16) {
                    Text(L("So kommen Updates zu dir", "How updates reach you")).font(SimsTheme.font(20, weight: 700))
                    Toggle(L("Beim Start und alle 24 Stunden prüfen", "Check at launch and every 24 hours"), isOn: $model.automaticChecks)
                    Toggle(L("Neue stabile Gesamtversion automatisch laden", "Automatically download new stable whole-app releases"), isOn: $model.automaticDownloads)
                    Toggle(L("Bereitgestelltes Update beim Beenden installieren und neu starten", "Install prepared updates when quitting and restart"), isOn: $model.installOnQuit)
                    Text(L("Während Export oder Mac-Vorgängen wartet die Installation. Das Update ersetzt die gesamte App gemeinsam mit ihren Komponenten; Spielinstallationen und Spielstände werden nicht angefasst.", "Installation waits while exports or Mac operations are running. The update replaces the whole app together with its components; game installations and saves are not touched.")).font(SimsTheme.font(14)).foregroundStyle(SimsTheme.muted)
                }.font(SimsTheme.font(16)).simsPanel()
            }.padding(.horizontal, 28).padding(.bottom, 28)
        }
    }
}

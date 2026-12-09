import Foundation
import Observation

enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case de, en
    var id: String { rawValue }
    var locale: Locale { Locale(identifier: rawValue) }
    var label: String { rawValue.uppercased() }
}

@MainActor @Observable
final class LanguageSettings {
    static let shared = LanguageSettings()
    private static let preferenceKey = "PortToIos.interfaceLanguage"
    @ObservationIgnored private let defaults: UserDefaults

    var language: AppLanguage {
        didSet { defaults.set(language.rawValue, forKey: Self.preferenceKey) }
    }

    init(defaults: UserDefaults = .standard, preferredLanguages: [String] = Locale.preferredLanguages) {
        self.defaults = defaults
        if let stored = defaults.string(forKey: Self.preferenceKey), let selected = AppLanguage(rawValue: stored) {
            language = selected
        } else {
            language = preferredLanguages.first?.lowercased().hasPrefix("de") == true ? .de : .en
        }
    }
}

/// Reads the observable preference during SwiftUI body evaluation.
@MainActor func L(_ de: String, _ en: String) -> String {
    LanguageSettings.shared.language == .de ? de : en
}

/// Localizes legacy engine/model messages at the presentation boundary. The
/// Sendable engine keeps its original diagnostics and never accesses UI state.
/// Anchored templates preserve captured filenames, IDs, versions and tool output.
@MainActor func LT(_ source: String) -> String {
    let translated = LanguageSettings.shared.language == .en ? LegacyEnglishText.translate(source) : source
    return abbreviatedHomePath(in: translated)
}

private func abbreviatedHomePath(in text: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    guard home != "/", !home.isEmpty, text.contains(home) else { return text }
    let pattern = NSRegularExpression.escapedPattern(for: home) + #"(?=/|$|[\s\"'“”‘’»›)])"#
    return text.replacingOccurrences(of: pattern, with: "~", options: .regularExpression)
}

private enum LegacyEnglishText {
    static func translate(_ source: String) -> String {
        if let exact = messages[source] { return exact }
        if source.contains("\n") {
            return source.components(separatedBy: "\n").map(translate).joined(separator: "\n")
        }
        // The Mac controller joins preflight errors with semicolons. Split only
        // when every resulting diagnostic matches a known complete template;
        // otherwise preserve semicolons inside filenames and unknown output.
        if source.contains("; ") {
            let parts = source.components(separatedBy: "; ")
            if parts.count <= 8, let translated = knownSequence(parts), translated.count > 1 {
                return translated.joined(separator: "; ")
            }
        }
        return knownSingle(source) ?? source
    }

    private static func knownSingle(_ source: String) -> String? {
        if let exact = messages[source] { return exact }
        for rule in rules {
            if let translated = rule.translate(source) { return translated }
        }
        return nil
    }

    private static func knownSequence(_ parts: [String]) -> [String]? {
        guard !parts.isEmpty else { return [] }
        for count in 1...parts.count {
            if let first = knownSingle(parts.prefix(count).joined(separator: "; ")),
               let remainder = knownSequence(Array(parts.dropFirst(count))) {
                return [first] + remainder
            }
        }
        return nil
    }

    private static let messages: [String: String] = [
        "Bereit für dein Projekt": "Ready for your project",
        "Installation wird geprüft …": "Checking installation…",
        "Installation passt zum Portierungsprofil": "Installation matches the port profile",
        "Installation benötigt Aufmerksamkeit": "Installation needs attention",
        "iOS-Build erkannt": "iOS build detected",
        "Installation konnte nicht vorbereitet werden": "The installation could not be prepared",
        "Packs und Delta-Dateien werden geprüft …": "Checking packs and Delta files…",
        "Inhalte konnten nicht vorbereitet werden": "The content could not be prepared",
        "Port wird vorbereitet …": "Preparing the port…",
        "Export wird vorbereitet …": "Preparing export…",
        "Archiv geprüft und exportiert": "Archive verified and exported",
        "Export nicht abgeschlossen": "Export not completed",
        "Vorgang wird abgebrochen …": "Cancelling…",
        "Abbruch angefordert. Die Arbeitskopie wird bereinigt.": "Cancellation requested. Cleaning up the working copy.",
        "Vorgang abgebrochen": "Operation cancelled",
        "Vorgang abgebrochen. Die Quelldateien bleiben unverändert.": "Operation cancelled. The source files are unchanged.",
        "Start & Laden": "Startup & loading",
        "Touch & Eingaben": "Touch & input",
        "Menüs & Scrollen": "Menus & scrolling",
        "Automatische Pack-Erkennung": "Automatic pack discovery",
        "Bereinigte Bibliotheksverweise aus dem KravaSign-Fix bleiben im Laufzeitmodul enthalten.": "The runtime includes the corrected library references from the KravaSign fix.",
        "Touch, Pencil, Maus und Tastatur; proportionaler Scrollweg und abgesicherter Abschluss schneller Wischer.": "Touch, Pencil, mouse and keyboard; proportional scrolling and reliable completion of fast swipes.",
        "Kontextlisten und letzte Scrollstrecke bei verschachtelten Aufrufen. Build und drei Abschlussprüfungen bestanden.": "Context lists and final scroll movement during nested calls. Build and three final checks passed.",
        "Kompatible vollständige Pack-/Delta-Paare auch ohne hinterlegten Einzeleintrag erkennen. Spieldaten ins IPA einbauen oder später über die Dateien-App ergänzen.": "Recognize compatible complete pack/Delta pairs even without a predefined inventory. Include game data in the IPA or import it later with Files.",
        "Das integrierte Sims-4-Portierungsprofil fehlt. Bitte die vollständige App „sims.“ verwenden.": "The bundled Sims 4 port profile is missing. Use the complete sims. app.",
        "Für eingebaute Inhalte ist eine passende Mac-Installation erforderlich.": "A compatible Mac installation is required to embed content.",
        "Bitte eine passende Installation oder das integrierte Laufzeitprofil auswählen.": "Select a compatible installation or the bundled runtime profile.",
        "Prüfen": "Checking", "Vorbereiten": "Preparing", "Signatur": "Signatures",
        "Verpacken": "Packaging", "Verifizieren": "Verifying", "Fertig": "Done", "Inhalte": "Content",
        "App-Struktur und iOS-Binärdateien prüfen …": "Checking the app structure and iOS binaries…",
        "Dateiinhalte als SHA-256-Snapshot erfassen …": "Recording a SHA-256 snapshot of the files…",
        "Vorhandene Signaturen ausschließlich aus der Arbeitskopie entfernen …": "Removing existing signatures from the working copy…",
        "Payload als unsigniertes IPA-Archiv komprimieren …": "Compressing Payload into an unsigned IPA archive…",
        "Archivintegrität und Payload-Struktur prüfen …": "Checking archive integrity and Payload structure…",
        "Portierungsprofil und ausgewählte Installation erneut prüfen …": "Rechecking the port profile and selected installation…",
        "Diese App ist kein vollständiges iOS-Geräte-Bundle. Eine macOS-App benötigt zuerst ein passendes Portierungsrezept; Umbenennen oder Verpacken allein konvertiert sie nicht.": "This app is not a complete iOS device bundle. A macOS app first needs a compatible port recipe; renaming or packaging it does not convert it.",
        "Bitte .ipa oder .zip als Dateiendung verwenden.": "Use the .ipa or .zip file extension.",
        "Das Exportziel darf nicht innerhalb der ausgewählten App liegen.": "The export destination cannot be inside the selected app.",
        "Die Zieldatei existiert bereits. Bitte einen neuen Namen wählen.": "The destination file already exists. Choose a new name.",
        "Die Quelle hat sich während des Kopierens geändert. Bitte erneut prüfen und exportieren.": "The source changed while it was being copied. Check it again before exporting.",
        "Die Arbeitskopie ist kein gültiges iOS-Geräte-Bundle.": "The working copy is not a valid iOS device bundle.",
        "Die Arbeitskopie enthält noch Signaturdaten; es wurde nichts veröffentlicht.": "The working copy still contains signature data; no output was published.",
        "Das fertige Archiv hat eine unerwartete Struktur; es wurde nichts veröffentlicht.": "The completed archive has an unexpected structure; no output was published.",
        "Bitte einen lokalen Ordner auswählen.": "Select a local folder.",
        "Bitte einen regulären Ordner statt einer Verknüpfung auswählen.": "Select a regular folder instead of a symbolic link.",
        "Der App-Inhalt lässt sich nicht lesen.": "The app contents could not be read.",
        "Das Bundle enthält mehr als 50.000 Einträge und kann hier nicht geprüft werden.": "The bundle contains more than 50,000 entries and cannot be checked here.",
        "Das Bundle enthält einen nicht unterstützten Dateinamen.": "The bundle contains an unsupported filename.",
        "Bitte ein .app-Bundle auswählen.": "Select an .app bundle.",
        "Die Info.plist liegt außerhalb des App-Bundles.": "Info.plist is outside the app bundle.",
        "Die Info.plist ist leer oder ungewöhnlich groß.": "Info.plist is empty or unusually large.",
        "In der Info.plist fehlt ein sicherer, gültiger Name für die Programmdatei.": "Info.plist is missing a safe, valid executable name.",
        "Die Programmdatei liegt außerhalb des App-Bundles.": "The executable is outside the app bundle.",
        "Die Programmdatei ist keine reguläre Datei.": "The executable is not a regular file.",
        "Die Hauptdatei ist keine unterstützte ausführbare Mach-O-Datei.": "The main file is not a supported Mach-O executable.",
        "Die Hauptdatei besitzt keine Ausführungsberechtigung.": "The main file does not have executable permissions.",
        "Die Bundle-ID fehlt.": "The bundle ID is missing.",
        "Die unterstützte Plattform in der Info.plist ist nicht iPhoneOS.": "The supported platform in Info.plist is not iPhoneOS.",
        "Das erzeugte ZIP besitzt eine beschädigte oder nicht unterstützte Verzeichnisstruktur.": "The generated ZIP has a damaged or unsupported directory structure.",
        "Die Werkzeugausgabe überschreitet das sichere Größenlimit.": "The tool output exceeds the safe size limit.",
        "Das Portierungsprofil ist unvollständig oder verwendet ein unbekanntes Format.": "The port profile is incomplete or uses an unknown format.",
        "Dem Profil fehlt das Grundspiel-Inventar.": "The profile is missing the base-game inventory.",
        "Das Pack-Inventar passt nicht zum Portierungsprofil.": "The pack inventory does not match the port profile.",
        "Grundspielversion und Pack-Inventar stimmen nicht überein.": "The base-game version and pack inventory do not match.",
        "Das Pack-Inventar enthält einen ungültigen Eintrag.": "The pack inventory contains an invalid entry.",
        "Die native Pack-Zuordnung passt nicht zum geprüften Inventar.": "The native pack mapping does not match the verified inventory.",
        "Die Laufzeitdatei stimmt nicht mit dem geprüften Profil überein.": "The runtime file does not match the verified profile.",
        "Bitte die installierte Mac-App von Die Sims 4 auswählen.": "Select the installed Sims 4 Mac app.",
        "Die Mac-App enthält keinen sicheren Namen für die Programmdatei.": "The Mac app does not contain a safe executable name.",
        "Die Programmdatei wurde nicht für dieses Portierungsprofil geprüft. Bitte die passende Installation verwenden.": "The executable has not been verified for this port profile. Use the matching installation.",
        "Kein Pack-Ordner ausgewählt oder gefunden.": "No pack folder was selected or found.",
        "Der passende Delta-Ordner fehlt.": "The matching Delta folder is missing.",
        "Pack- und Delta-Inhaltsversion passen nicht zusammen.": "The pack and Delta content versions do not match.",
        "Die native Pack-Zuordnung fehlt.": "The native pack mapping is missing.",
        "Die Installation muss mit diesem Profil erneut geprüft werden.": "The installation needs to be checked again against this profile.",
        "Der Bauplan enthält doppelte Zielpfade.": "The build plan contains duplicate destination paths.",
        "Das Inhaltsinventar ist leer, zu groß oder enthält doppelte Pfade.": "The content inventory is empty, too large, or contains duplicate paths.",
        "Das Inhaltsinventar enthält einen ungültigen Dateieintrag.": "The content inventory contains an invalid file entry.",
        "Ungültiger SHA-256-Wert im Inhaltsinventar.": "Invalid SHA-256 value in the content inventory.",
        "Ungültiger Paketkopf im Inhaltsinventar.": "Invalid package header in the content inventory.",
        "Das Pack-Inventar überschreitet die Grenzen der Laufzeitprüfung.": "The pack inventory exceeds the runtime validation limits.",
        "Ein Pack enthält ungültige Versionsmetadaten.": "A pack contains invalid version metadata.",
        "Ein Pack-Inventar enthält nicht alle Pflichtdateien.": "A pack inventory is missing required files.",
        "Der Pack-Ordner enthält ungewöhnlich viele Einträge.": "The pack folder contains an unusually large number of entries.",
        "Der zusätzliche Pack-Ordner lässt sich nicht lesen.": "The additional pack folder could not be read.",
        "Ein zusätzlicher Pack-Ordner enthält zu viele Einträge.": "An additional pack folder contains too many entries.",
        "Ein Pack-Pfad verlässt den ausgewählten Ordner.": "A pack path leaves the selected folder.",
        "Dem zusätzlichen Pack fehlt Version.ini.": "The additional pack is missing Version.ini.",
        "Die Pack-Versionsdatei ist unvollständig.": "The pack version file is incomplete.",
        "Der Inhaltsordner enthält zu viele Einträge.": "The content folder contains too many entries.",
        "Ein Inhaltsordner verweist außerhalb der ausgewählten Quelle.": "A content folder points outside the selected source.",
        "Die Versionsdatei ist leer oder ungewöhnlich groß.": "The version file is empty or unusually large.",
        "Die Versionsdatei enthält zu viele Zeilen.": "The version file contains too many lines.",
        "Die Versionsdatei enthält nicht unterstützte Textzeichen.": "The version file contains unsupported characters.",
        "Die Versionsdatei enthält mehrdeutige oder ungültige Angaben.": "The version file contains ambiguous or invalid values.",
        "Die Versionsdatei enthält keine unterstützten Versionsangaben.": "The version file contains no supported version values.",
        "Das Pack-Inventar entspricht nicht dem Format der Laufzeitprüfung.": "The pack inventory does not match the runtime validation format.",
        "Das Profil enthält eine ungültige Dateigröße.": "The profile contains an invalid file size.",
        "Die Inhaltsmenge überschreitet das unterstützte Größenlimit.": "The content exceeds the supported size limit.",
        "Das Portierungsprofil hat sich seit der Auswahl geändert. Bitte erneut prüfen.": "The port profile has changed since selection. Check it again.",
        "Für eingebettete Inhalte fehlt die Mac-Installation.": "The Mac installation is missing for embedded content.",
        "Die Inhaltsauswahl hat sich verändert. Bitte erneut prüfen.": "The content selection has changed. Check it again.",
        "Das Exportziel darf nicht in der Installation, im Packs-Ordner oder im Portierungsprofil liegen.": "The export destination cannot be inside the installation, pack folder, or port profile.",
        "Das Runtime-Archiv ist leer.": "The runtime archive is empty.",
        "Die Runtime-Kopie stimmt nicht mit dem freigegebenen Profil überein.": "The runtime copy does not match the approved profile.",
        "Das Runtime-Archiv enthält unerwartete Pfade.": "The runtime archive contains unexpected paths.",
        "Die extrahierte Runtime passt nicht zum Portierungsprofil.": "The extracted runtime does not match the port profile.",
        "Runtime und Inhaltsmanifest passen nicht zusammen.": "The runtime and content manifest do not match.",
        "Diese Runtime unterstützt den gebündelten Inhaltsmodus noch nicht.": "This runtime does not support embedded content yet.",
        "Diese Runtime unterstützt automatisch erkannte Packs noch nicht. Bitte ein aktualisiertes Portierungsprofil verwenden.": "This runtime does not support automatically discovered packs yet. Use an updated port profile.",
        "Die Runtime-Vorlage enthält bereits Spieldaten. Bitte ein unverändertes Runtime-Profil verwenden.": "The runtime template already contains game data. Use an unchanged runtime profile.",
        "Der Inhaltsplan enthält einen unsicheren Zielpfad.": "The content plan contains an unsafe destination path.",
        "Die Arbeitskopie konnte nicht sicher erstellt werden.": "The working copy could not be created safely.",
        "Die geprüfte Datei ist keine reguläre Datei.": "The checked file is not a regular file.",
        "Unbekannt": "Unknown", "iOS-Simulator": "iOS Simulator",
        // Existing Mac controller output remains unchanged on disk. These are
        // presentation-only translations of its progress and refusal messages.
        "Dateien und Metadaten prüfen": "Checking files and metadata",
        "Separate APFS-Kopie vorbereiten": "Preparing a separate APFS copy",
        "Vorbereitete Dateien vollständig auf das Volume schreiben": "Flushing all prepared files to the volume",
        "Originalsignatur prüfen": "Checking the original signature",
        "Nur die vorbereitete Mac-Kopie signieren": "Signing the prepared Mac copy",
        "Geprüfte App atomar wechseln": "Atomically switching the verified app",
        "Modus gewechselt; Spiel wird nicht gestartet": "Mode switched; the game will not be launched",
        "Originalzustand erkannt": "Original state detected",
        "Manueller Spieltest steht aus": "A manual game test is still required",
        "Original ist zur Wiederherstellung geprüft": "Original verified for restoration",
        "Mac-Kopie vorbereitet; installierte App unverändert": "Mac copy prepared; the installed app is unchanged",
        "Originalzustand ist bereits aktiv": "The original state is already active",
        "Keine unterbrochene Transaktion": "No interrupted transaction",
        "Zustand vor dem unterbrochenen Wechsel wiederhergestellt": "The state before the interrupted switch has been restored",
        "Alle App-Bytes, Signaturen und gesicherten Metadaten geprüft": "All app bytes, signatures and backed-up metadata verified",
        "Manuelle Messung gespeichert": "Manual measurement saved",
        "Installation oder Werkzeug zuerst prüfen": "Check the installation or tool first",
        "Unterbrochener Wechsel wartet auf Wiederherstellung": "An interrupted switch is awaiting recovery",
        "Lokaler Modus für den Pack-Marker erforderlich": "A local mode is required for the pack marker",
        "Statusdatei ist ein Link": "The state file is a symbolic link",
        "Zu viele erweiterte Dateiattribute": "Too many extended file attributes",
        "Dateiattribute wurden während der Prüfung geändert": "File attributes changed during validation",
        "Dateiattribut kann nicht sicher gelesen werden": "A file attribute could not be read safely",
        "Dateiattribut wurde während der Prüfung geändert": "A file attribute changed during validation",
        "App-Verzeichnis wurde während der Prüfung geändert": "The app directory changed during validation",
        "Kopierziel existiert bereits": "The copy destination already exists",
        "APFS-Kopie wurde nicht erstellt": "The APFS copy was not created",
        "App und Sicherung müssen auf demselben Volume liegen": "The app and backup must be on the same volume",
        "Versionsprofil fehlt": "The version profile is missing",
        "Statusordner darf nicht im Spiel liegen": "The state folder cannot be inside the game",
        "Spiel darf nicht im Statusordner liegen": "The game cannot be inside the state folder",
        "Spiel und Statusordner müssen auf demselben APFS-Volume liegen": "The game and state folder must be on the same APFS volume",
        "Der atomare Moduswechsel benötigt ein APFS-Volume": "Atomic mode switching requires an APFS volume",
        "Statusordner gehört einem anderen Benutzer": "The state folder belongs to another user",
        "Installationssperre gehört einem anderen Benutzer": "The installation lock belongs to another user",
        "Dieser Spielbuild lädt lokale Packs nur aus „The Sims 4 Packs“ neben der App; ein anderer Pack-Pfad ist noch nicht unterstützt": "This game build loads local packs only from The Sims 4 Packs next to the app; another pack location is not supported yet",
        "Installationssperre gehört zu einer anderen App": "The installation lock belongs to another app",
        "Ungültige Installationsregistrierung": "Invalid installation registration",
        "Registrierter Statusordner gehört zu einer anderen App": "The registered state folder belongs to another app",
        "Statusordner gehört zu einer anderen Spielinstallation": "The state folder belongs to another game installation",
        "Ein anderer Moduswechsel läuft bereits": "Another mode switch is already running",
        "Installationssperre wurde während der Prüfung geändert; erneut prüfen": "The installation lock changed during validation; check again",
        "Während der Prüfung wurde ein Wechsel gestartet; erneut prüfen": "A switch started during validation; check again",
        "Lokale Modi benötigen einen Mac mit Apple Silicon (nativ, ohne Rosetta)": "Local modes require an Apple Silicon Mac running natively, without Rosetta",
        "Unterbrochener Wechsel: zuerst „Wechsel Wiederherstellen“ ausführen": "An interrupted switch was found: use Recover switch first",
        "Ungültiger Manifestname": "Invalid manifest name",
        "Sicherungsmanifest fehlt": "The backup manifest is missing",
        "Sicherungsmanifest wurde verändert": "The backup manifest has changed",
        "Die installierte App wurde seit dem letzten Wechsel geändert. Kein Überschreiben; Sicherung bleibt erhalten.": "The installed app changed after the last switch. It will not be overwritten; the backup is preserved.",
        "Aktiver Zustand ist nicht vollständig dokumentiert": "The active state is not fully documented",
        "Installierte App wurde außerhalb des Werkzeugs geändert": "The installed app was changed outside this tool",
        "Originalsicherung ist verändert; Vorbereitung gestoppt": "The original backup has changed; preparation stopped",
        "Kopie entspricht nicht dem Original": "The copy does not match the original",
        "Original wurde während der Vorbereitung geändert": "The original changed during preparation",
        "Vorbereitete Kopie/Sicherung wurde verändert": "The prepared copy or backup has changed",
        "Sicherung liegt auf anderem Volume": "The backup is on another volume",
        "Unerwartete Verzeichnisidentität nach Wechsel": "Unexpected directory identity after the switch",
        "Zuerst den gewünschten Modus vorbereiten": "Prepare the desired mode first",
        "Gewünschter Modus ist nicht vorbereitet": "The desired mode has not been prepared",
        "Vorbereiteter Modus gehört zu einem anderen Pack-Pfad; erneut vorbereiten": "The prepared mode belongs to another pack location; prepare it again",
        "Vorbereiteter Modus stammt von einer älteren Werkzeugversion; erneut vorbereiten": "The mode was prepared by an older tool version; prepare it again",
        "Vorbereiteter Modus enthält einen älteren Programmfix; erneut vorbereiten": "The prepared mode contains an older program fix; prepare it again",
        "Originalsicherung verändert; Wechsel gestoppt": "The original backup has changed; switch stopped",
        "Transaktion gehört zu anderer App": "The transaction belongs to another app",
        "Transaktionsziel liegt außerhalb des Statusordners": "The transaction destination is outside the state folder",
        "Transaktionsdateien wurden extern ersetzt; keine automatische Wiederherstellung": "The transaction files were replaced externally; automatic recovery is unavailable",
        "Vorheriger Zustand wurde verändert; Sicherungen bleiben erhalten": "The previous state has changed; backups are preserved",
        "Originalsicherung verändert": "The original backup has changed",
        "Bekannter lokaler Modus erkannt. Verwaltungszustand und vollständige Originalsicherung fehlen. Eine unveränderte Original-App importieren, um Moduswechsel wieder zu ermöglichen.": "A known local mode was recognized. Its management state and complete original backup are missing. Import an unmodified original app to enable mode switching again.",
        "Vollständige Originalsicherung oder Sicherungsmanifest fehlt; Moduswechsel sind gesperrt.": "The complete original backup or its manifest is missing; mode switching is unavailable.",
        "Kein bekannter lokaler Modus erkannt": "No known local mode was recognized",
        "Ungültiges Profil für bekannte lokale Modi": "Invalid profile for known local modes",
        "Ein Verwaltungszustand existiert bereits; Original-Import ist nicht verfügbar": "Management state already exists; original app import is unavailable",
        "Original-App muss getrennt von Spiel, Packs und Statusordner liegen": "The original app must be separate from the game, packs and state folder",
        "Original-App muss für die sichere APFS-Kopie auf demselben Volume liegen": "The original app must be on the same volume for a safe APFS copy",
        "Importierte Kopie entspricht nicht der Original-App": "The imported copy does not match the original app",
        "Verwaltungszustand wurde während des Imports angelegt; Import gestoppt": "Management state was created during import; import stopped",
        "Original-App wurde während des Imports geändert": "The original app changed during import",
        "Installierte App wurde während des Imports geändert": "The installed app changed during import",
        "Importierte Originalsicherung wurde während der Prüfung geändert": "The imported original backup changed during verification",
        "Original-App geprüft und als Sicherung importiert; installierte App unverändert": "Original app verified and imported as a backup; the installed app is unchanged",
        "Sicherungsmanifest fehlt oder ist ungültig": "The backup manifest is missing or invalid",
        "Installierte App wurde während der Prüfung geändert": "The installed app changed during verification",
        "Bekannter lokaler Modus und installierte App geprüft; Verwaltungszustand und vollständige Originalsicherung fehlen": "Known local mode and installed app verified; management state and the complete original backup are missing",
        "Ungültiger Messmodus oder Messabschnitt": "Invalid measurement mode or stage",
        "Ladezeit muss zwischen 0 und 86400 Sekunden liegen": "Loading time must be between 0 and 86,400 seconds",
        "Notiz ist zu lang": "The note is too long",
        "Vorgang unterbrochen. Status zeigt eine gegebenenfalls nötige Wiederherstellung.": "Operation interrupted. Check status to see whether recovery is required.",
        "Der Controller hat ungültige Daten geliefert. Prüfe den Status erneut.": "The controller returned invalid data. Check the status again.",
        "Kein gültiges Ergebnis erhalten.": "No valid result was received.",
        "Die Profildatei ist ungültig oder zu groß.": "The profile file is invalid or too large.",
        "Die Profilliste ist ungültig. Vorhandene Profile wurden nicht überschrieben.": "The profile list is invalid. Existing profiles have not been overwritten.",
        "Verwende einen Profilnamen mit bis zu 80 Zeichen. Gespeicherte Profilangaben dürfen keine Steuerzeichen enthalten.": "Use a profile name of up to 80 characters. Stored profile details must not contain control characters.",
        "Bitte gültige absolute Ordnerpfade verwenden.": "Use valid absolute folder paths.",
        "Wähle die Spiel-App mit der Endung .app.": "Choose the game application ending in .app.",
        "Spiel-App und Sicherungsordner müssen getrennt liegen.": "The game application and backup folder must be separate.",
        "Profile derselben Installation müssen denselben Sicherungsordner nutzen.": "Profiles for the same installation must share its backup folder.",
        "Jede Spielinstallation braucht einen eigenen Sicherungsordner.": "Each game installation needs its own backup folder.",
        "Die Profildatei darf nicht über eine Verknüpfung gespeichert werden.": "The profile file must not be stored through a symbolic link.",
        "Für diese Installation bestehen bereits Sicherungen oder eine Wiederherstellung. Lege für andere Installations- oder Sicherungspfade ein neues Profil an.": "This installation already has backups or recovery state. Create a new profile for a different installation or backup location."
    ]

    private static let rules: [TextRule] = [
        .init("Prüfe Inhalte: {}", "Checking content: $1"),
        .init("Prüfe {}", "Checking $1"),
        .init("{} Dateien · {}", "$1 files · $2"),
        .init("Spielversion {} · {} Packs erfasst", "Game version $1 · $2 packs found"),
        .init("{} gültige Packs ausgewählt · Laufzeit {}", "$1 valid packs selected · Runtime $2"),
        .init("{}-Build erkannt", "$1 build detected"),
        .init("Bekanntes Kompatibilitätsmodul {} erkannt.", "Known compatibility module $1 detected."),
        .init("{} Packs geprüft · {} ausgewählt", "$1 packs checked · $2 selected"),
        .init("{} lokale Packs gefunden", "$1 local packs found"),
        .init("Exportziel: {}", "Export destination: $1"),
        .init("Fertig: {}", "Done: $1"),
        .init("Der Pack-Ordner {} ist eine Verknüpfung. Bitte einen regulären Ordner auswählen.", "The pack folder $1 is a symbolic link. Select a regular folder."),
        .init("Am Exportziel sind mindestens {} freier Speicher erforderlich.", "The export destination needs at least $1 of free space."),
        .init("Am Exportziel sind {} freier Speicher erforderlich; verfügbar sind {}.", "The export destination needs $1 of free space; $2 is available."),
        .init("{} Dateien in eine Arbeitskopie übernehmen …", "Copying $1 files to a working copy…"),
        .init("Archivinhalt stimmt nicht mit der Arbeitskopie überein. Fehlend: {}. Unerwartet: {}.", "The archive contents do not match the working copy. Missing: $1. Unexpected: $2."),
        .init("{} wurde geprüft und exportiert. Separates Signieren und ein Gerätetest stehen noch aus.", "$1 was verified and exported. Separate signing and a device test are still required."),
        .init("Die Verknüpfung {} zeigt außerhalb der App oder auf ein fehlendes Ziel.", "The symbolic link $1 points outside the app or to a missing target."),
        .init("{} ist keine reguläre Datei oder ein Ordner.", "$1 is not a regular file or folder."),
        .init("Die Datei {} hat sich während der Prüfung geändert.", "The file $1 changed during validation."),
        .init("{} Binärdatei(en) passen nicht eindeutig zu iOS-Geräten: {}.", "$1 binaries are not clearly compatible with iOS devices: $2."),
        .init("Beschädigte oder nicht unterstützte Mach-O-Struktur: {}.", "Damaged or unsupported Mach-O structure: $1."),
        .init("{} meldet einen Fehler ({}). {}", "$1 reported an error ($2). $3"),
        .init("Diese Installation passt nicht zum Profil. Unterstützt wird Die Sims 4 {}.", "This installation does not match the profile. The supported Sims 4 version is $1."),
        .init("{} ist in der geprüften nativen Pack-Zuordnung nicht enthalten. Ein aktualisiertes Portierungsprofil ist erforderlich.", "$1 is not included in the verified native pack mapping. An updated port profile is required."),
        .init("Die Delta-Version {} passt nicht zur unterstützten Spielversion {}. Ein aktualisiertes Portierungsprofil ist erforderlich.", "Delta version $1 does not match supported game version $2. An updated port profile is required."),
        .init("Die Inhaltsversionen gehören nicht zum Pack-Ordner {}. Bitte das passende vollständige Pack mit seinem Delta-Ordner verwenden.", "The content versions do not belong to pack folder $1. Use the matching complete pack and its Delta folder."),
        .init("{} ist nicht vollständig geprüft und kann nicht übernommen werden.", "$1 has not been fully verified and cannot be included."),
        .init("{} muss ein regulärer Ordner sein.", "$1 must be a regular folder."),
        .init("{} muss eine reguläre Datei sein.", "$1 must be a regular file."),
        .init("{} ist leer oder ungewöhnlich groß.", "$1 is empty or unusually large."),
        .init("{} hat sich während des Lesens geändert.", "$1 changed while it was being read."),
        .init("{} hat sich während der Prüfung geändert.", "$1 changed during validation."),
        .init("{} lässt sich nicht sicher öffnen.", "$1 could not be opened safely."),
        .init("{} ist eine nicht unterstützte Verknüpfung.", "$1 is an unsupported symbolic link."),
        .init("Der zusätzliche Pack enthält einen unsicheren Pfad: {}.", "The additional pack contains an unsafe path: $1."),
        .init("Der zusätzliche Pack enthält eine leere, besondere oder nicht unterstützte Datei: {}.", "The additional pack contains an empty, special, or unsupported file: $1."),
        .init("Der zusätzliche Pack enthält eine nicht unterstützte Datei: {}.", "The additional pack contains an unsupported file: $1."),
        .init("{} enthält keine unterstützte DBPF-Paketstruktur.", "$1 does not contain a supported DBPF package structure."),
        .init("{} lässt sich nicht lesen.", "$1 could not be read."),
        .init("Unerwartete Datei in {}: {}.", "Unexpected file in $1: $2."),
        .init("Unerwarteter Ordner in {}: {}.", "Unexpected folder in $1: $2."),
        .init("{} ist kein regulärer Inhalt.", "$1 is not regular content."),
        .init("{} ist unvollständig. Fehlend: {}.", "$1 is incomplete. Missing: $2."),
        .init("{} hat nicht die erwartete Größe.", "$1 does not have the expected size."),
        .init("{} stimmt nicht mit dem geprüften Inhalt überein.", "$1 does not match the verified content."),
        .init("{} enthält keinen passenden Paketkopf.", "$1 does not contain a matching package header."),
        .init("Die Versionsdatei von {} passt nicht zum Profil.", "The version file for $1 does not match the profile."),
        .init("Geprüfte Runtime {} vorbereiten …", "Preparing verified runtime $1…"),
        .init("{}/{} · {} von {} · {}", "$1/$2 · $3 of $4 · $5"),
        .init("Die Quelldatei kann nicht sicher geöffnet werden: {}.", "The source file could not be opened safely: $1."),
        .init("Größe oder Dateityp hat sich geändert: {}.", "The size or file type changed: $1."),
        .init("Die Arbeitskopie von {} konnte nicht angelegt werden ({}).", "The working copy of $1 could not be created ($2)."),
        .init("Die Quelle wächst während des Kopierens: {}.", "The source is growing during copying: $1."),
        .init("Der Paketkopf hat sich seit der Prüfung verändert: {}.", "The package header changed after validation: $1."),
        .init("Die Paketstruktur hat sich seit der Prüfung verändert: {}.", "The package structure changed after validation: $1."),
        .init("Die Quelle wurde während des Kopierens verändert: {}.", "The source changed during copying: $1."),
        .init("Die Dateiprüfsumme stimmt nicht mit dem Profil überein: {}.", "The file checksum does not match the profile: $1."),
        .init("Die Arbeitskopie stimmt nicht mit der Quelle überein: {}.", "The working copy does not match the source: $1."),
        .init("Die Datei kann nicht sicher geprüft werden: {}.", "The file could not be checked safely: $1."),
        .init("Unsichere oder zu große Statusdatei: {}", "Unsafe or oversized state file: $1"),
        .init("Verknüpfte Pfade werden nicht geändert: {}", "Symbolic-link paths will not be changed: $1"),
        .init("Keine normale Datei: {}", "Not a regular file: $1"),
        .init("Datei wurde während der Prüfung geändert: {}", "File changed during validation: $1"),
        .init("{} fehlgeschlagen: {}", "$1 failed: $2"),
        .init("Spiel und EA App einschließlich Hintergrund-/Update-Prozesse beenden: {}", "Close the game and EA app, including background and update processes: $1"),
        .init("ACL kann nicht gelesen werden: {}", "The ACL could not be read: $1"),
        .init("App-Ordner fehlt: {}", "The app folder is missing: $1"),
        .init("Unbekannter Dateityp: {}", "Unknown file type: $1"),
        .init("App wird parallel geändert: {}", "The app is being changed concurrently: $1"),
        .init("App wurde während der Prüfung geändert: {}", "The app changed during validation: $1"),
        .init("Kein vorhandener übergeordneter Ordner: {}", "No existing parent folder: $1"),
        .init("Spielordner ist nicht lesbar: {}", "The game folder is not readable: $1"),
        .init("Installationsordner ist nicht beschreibbar: {}", "The installation folder is not writable: $1"),
        .init("Statuspfad ist kein Ordner: {}", "The state path is not a folder: $1"),
        .init("Statusordner ist nicht beschreibbar: {}", "The state folder is not writable: $1"),
        .init("Pack-Ordner ist kein lesbarer Ordner: {}", "The pack folder is not a readable directory: $1"),
        .init("Diese Installation hat einen aktiven Zustand in einem anderen Statusordner: {}", "This installation has an active state in another state folder: $1"),
        .init("Ungültige Sperrdatei: {}", "Invalid lock file: $1"),
        .init("Werkzeugdatei fehlt oder wurde verändert: {}", "A tool file is missing or has changed: $1"),
        .init("Unbekannte Spielversion oder geänderte Originaldatei: {}", "Unknown game version or modified original file: $1"),
        .init("Lokaler Modus stimmt nicht mit dem geprüften Profil überein: {}", "The local mode does not match the verified profile: $1"),
        .init("Ausgewählte Original-App fehlt: {}", "The selected original app is missing: $1"),
        .init("Spiel/EA-Prozesse laufen: {}", "Game or EA processes are running: $1")
    ]
}

private struct TextRule: Sendable {
    let expression: NSRegularExpression
    let replacement: String

    init(_ germanTemplate: String, _ replacement: String) {
        let pattern = germanTemplate.components(separatedBy: "{}")
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "(.*?)")
        expression = try! NSRegularExpression(pattern: "\\A" + pattern + "\\z", options: [.dotMatchesLineSeparators])
        self.replacement = replacement
    }

    func translate(_ source: String) -> String? {
        let range = NSRange(source.startIndex..<source.endIndex, in: source)
        guard expression.firstMatch(in: source, range: range) != nil else { return nil }
        return expression.stringByReplacingMatches(in: source, range: range, withTemplate: replacement)
    }
}

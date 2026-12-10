# sims. · 0.5.0

[Release v0.5.0](https://github.com/TheHandsomeShr3k/sims/releases/tag/v0.5.0) · [Aktueller Stand](CURRENT_STATUS.md)

Neue Installationen verwenden unter **Aktualisierungen** direkt das offizielle Repository `https://github.com/TheHandsomeShr3k/sims`. Eine gespeicherte andere Quelle oder ausdrücklich getrennte Update-Verbindung bleibt erhalten.

**sims.** vereint die Mac-Spielmodi und **PortToIos** in einer nativen App für macOS 14 oder neuer auf Apple Silicon. Die gemeinsame Sidebar führt zu Spielmodus, Installation, Projekt, Inhalten, Port-Fixes, Export, Aktualisierungen und Profilen. Einen Ladezeiten-Bereich gibt es nicht mehr.

Die Oberfläche verwendet den boba.-Stil mit Sims-Farben, Baloo-Schrift und einer Wortmarke mit Kristall als i-Punkt. **DE / EN** schaltet die Sprache der Mac-App um. Die vorbereitete iOS-Laufzeit **1.38** enthält ihre Dateien-App-Anleitung ebenfalls auf Deutsch und Englisch.

Die Mac-Modi unterstützen **1.130.60.1230** und weiterhin **1.129.39.1230**. Das iOS-Port-Profil für **1.130.60.1230** und Laufzeit **1.38** ist vorbereitet. Es entfernt die zusätzliche Fragezeichen-Schaltfläche und passt automatische UI-Standardeinstellungen einmalig an die Bildschirmhöhe an; manuelle Werte bleiben erhalten. Der vollständige Export von **1.35** wurde privat und unsigniert in Google Drive ausgeliefert. Laufzeit 1.37 ist auf dem iPhone installiert; der korrigierte Skalierungswert ist übernommen. Der Nutzer hat bestätigt, dass der zuvor abgeschnittene CAS-Dialog vollständig sichtbar ist. Die vollständige neue IPA wird später aktualisiert. Gameplay, Speichern und erneutes Laden sind noch nicht vollständig getestet.

## Neu in 0.5.0: Spielstände, Geräte und Einstellungen

Die neuen Bereiche **Spielstände**, **Geräte**, **Bildschirm & Touch**, **Speicher** und **Reparatur** verwenden denselben Boba-Stil.

- Spielstände manuell und automatisch vor Mac-Moduswechseln und durch sims. verwalteten App-Updates sichern; Wiederherstellen sichert den bisherigen Stand zusätzlich. Der gewählte `saves`-Ordner gilt für den aktuellen macOS-Benutzer. Externe EA-Updates werden nicht abgefangen.
- Mac- und Geräte-Spielstände mit Datum, Prüfsummen und Konfliktanzeige vergleichen und einzelne Haushalte einschließlich ihrer Versionsdateien übertragen. Ein Geräteimport benötigt Laufzeit **1.38** und wird nach vollständiger Prüfung beim nächsten Spielstart atomar übernommen. Die alte Gerätefassung bleibt unter `Documents/BobaBackups` erhalten. Übertragung und bestätigte Übernahme sind getrennt sichtbar.
- Verbundene iPhones/iPads, installierte Laufzeit und letzte erfolgreiche Übertragung anzeigen. Freier Gerätespeicher stammt aus der letzten Laufzeitmessung; deren Zeitpunkt wird angezeigt.
- UI-Größe getrennt für iPhone/iPad sowie Scroll-Empfindlichkeit, Rechtsklick-Haltedauer, Zoom und Kameradrehung für Exporte speichern oder an ein geschlossenes Spiel auf dem Gerät senden. Automatisch bleibt Standard. Ein expliziter Skalierungs-Reset erfolgt einmalig; Touch-Änderungen setzen die Skalierung nicht zurück.
- Registrierte Exporte, ältere Sicherungen sowie eigene temporäre Übertragungen und alte Update-Builds gezielt löschen. Die neueste Sicherung bleibt geschützt. Gelöschte belegte Bytes und gemessene Änderung des freien Speichers werden getrennt ausgewiesen.
- Den Mac-Offline-Katalog prüfen und über den bestehenden abgesicherten Ablauf neu aufbauen. Bildschirm und Touch lassen sich separat zurücksetzen. Fehlende iOS-Spieldaten werden weiterhin konkret beim Start gemeldet und müssen aus der passenden Installation erneut übertragen werden.

Gerätezugriff benötigt lokal installiertes Xcode, ein vertrautes Gerät und Entwicklermodus. Die übrigen Funktionen benötigen kein Xcode. Es gibt keinen automatischen Cloud-Upload von Spielständen. Sicherungen liegen unter `~/Library/Application Support/sims-companion/Backups`. Die vollständige private Cloud-IPA bleibt wie vereinbart zunächst bei Laufzeit 1.35.

## Mac verwalten und nach iOS exportieren

Beide Bereiche teilen die ausgewählte Mac-Installation und ihren Pack-Pfad. Ihre Prüfergebnisse bleiben getrennt: Ein passendes Port-Profil bestätigt nicht automatisch, dass ein Mac-Moduswechsel möglich ist.

| Bereich | Verhalten |
|---|---|
| Mac-Spielmodus | Prüft den Zustand und kann nach einer ausdrücklichen Aktion eine vorbereitete Variante anwenden oder das gesicherte Original wiederherstellen. |
| PortToIos | Liest die ausgewählte Quelle und baut ein separates iOS-Archiv. Es verändert die Mac-Spielinstallation nicht. |
| Profile & Pfade | Verwaltet die lokalen Installations-, Pack- und Sicherungspfade. Ein Profilwechsel prüft die gewählte Quelle; er wendet keinen Spielmodus an. |
| Aktualisierungen | Aktualisiert die gesamte Mac-App mit ihren integrierten Werkzeugen, Laufzeit, Profilen und Fixes. |

Prüfungen und Exporte funktionieren lokal. Mac-Modi und Exporte benötigen kein separat installiertes Python, Homebrew oder Xcode und keinen Zugriff auf den ursprünglichen Entwicklungsordner; die neuen Gerätefunktionen verwenden dagegen Xcode. Die Prüfung von GitHub-Releases benötigt eine Internetverbindung.

## Mac-Spielmodi

| Modus | Verhalten |
|---|---|
| **Offline · lokale Packs** | Verwendet die vorbereitete lokale Variante und ihren geprüften Pack-Bestand im Offline-Modus. |
| **Online · EA-Original** | Verwendet den gesicherten Originalzustand. Online-Funktionen richten sich weiterhin nach EA und dem eigenen Konto. |
| **Online · lokale Packs** | Verwendet die lokale Pack-Variante mit der ursprünglichen Online-Initialisierung. Der konkrete Prüfstatus bleibt sichtbar. |

**Vorbereiten** prüft und erstellt eine separate Variante. Erst **Modus anwenden** wechselt die aktive Installation. **Original wiederherstellen** und die bei Bedarf angebotene Wiederherstellung eines unterbrochenen Wechsels sind eigene Aktionen. Die App startet weder das Spiel noch die EA-App.

Für **1.130.60.1230** bleibt eine einzige Spielinstallation aktiv. Ein temporärer APFS-Klon dient der Signaturprüfung und wird anschließend entfernt. Dauerhaft gesichert werden nur die ausgetauschten Originaldateien; ihre Inodes und Metadaten bleiben beim Wechsel erhalten. Ein Journal ermöglicht die Rückkehr zum Original nach einem unterbrochenen Dateiwechselschritt. Große Spieldaten, Packs und Spielstände werden dafür nicht dupliziert.

Unbekannte oder veränderte Dateien können den Mac-Moduswechsel sperren. Ein unbestätigter Zustand wird als solcher angezeigt und nicht als aktiver Modus ausgegeben. Vorbereiten, Anwenden und Wiederherstellen benötigen jeweils passende Prüfergebnisse. Eine erfolgreiche technische Vorbereitung ist kein bestätigter Spieltest.

Die bisherige Verwaltung für **1.129.39.1230** verwendet weiterhin vollständige APFS-App-Sicherungen. Fehlen dort nach einem Umzug oder Löschen die Verwaltungsdaten, erkennt die App den ausdrücklich hinterlegten lokalen Build anhand seiner Programm-, Ressourcen- und Signaturdateien. **Originalsicherung auswählen** übernimmt eine vollständige, unveränderte Original-App dieser Version nach Prüfung in eine separate Sicherung. Die ausgewählte Quelle und die installierte Spiel-App bleiben unverändert.

Ist keine Original-App mehr vorhanden, muss die Originalinstallation zunächst über die EA-App repariert oder erneut installiert und anschließend mit **Status aktualisieren** geprüft werden. Dabei kann EA eine neuere Spielversion installieren, für die ein aktualisiertes Kompatibilitätsprofil nötig ist. Die App führt diese Reparatur nicht selbst aus.

Für den Wechsel müssen Spiel, EA-App und relevante Hintergrundprozesse geschlossen sein. Der Controller beendet keine Prozesse. Installation und Sicherung müssen die APFS-, Volume- und Schreibrechtsprüfungen bestehen; lokale Modi benötigen den passenden Pack-Ordner neben der Spiel-App. Vorhandene Original-Sicherungen und Wiederherstellungsdaten werden weiterverwendet.

Ein Mac-Vorgang und ein Export, der dieselbe Installation liest, laufen nicht gleichzeitig. Eine laufende Mac-Transaktion wird nicht über den Export-Abbruch beendet; die App wartet vor dem Schließen auf ihren Abschluss.

## Deine Mac-Spieldaten werden in beiden Exportvarianten benötigt

Zum Spielen auf iPhone oder iPad brauchst du die vollständigen, kompatiblen **Data-Dateien deiner Sims-4-Mac-Installation**. Für zusätzliche gewünschte Packs brauchst du außerdem den vollständigen Pack-Ordner und die passenden Delta-Dateien.

Ein kleines Laufzeit-IPA enthält diese Spieldaten nicht. Nur die **Ordnerauswahl beim Export** ist dabei optional. Die Daten müssen anschließend auf das Gerät kopiert werden.

### Über die Dateien-App hinzufügen

Die Mac-App exportiert die integrierte Port-Laufzeit als kleines, unsigniertes IPA/ZIP ohne Spieldaten. Dafür muss beim Export noch kein Mac-Spielordner ausgewählt sein.

Nach dem Signieren und Installieren kopierst du die benötigten Data-Dateien und gewünschten Pack-/Delta-Paare aus der kompatiblen Mac-Installation in die sichtbaren Ordner der iOS-App. Die boba.-Anleitung erscheint in der iOS-Laufzeit einmal pro Laufzeitversion beziehungsweise Anleitung-Update automatisch; über **Hilfe zu Dateien & Inhalten** bleibt sie jederzeit erreichbar.

### Inhalte ins IPA einbauen

Die Mac-App übernimmt das Grundspiel und die ausgewählten, geprüften Pack-/Delta-Paare direkt in das IPA. Die Laufzeit liest sie aus dem Bundle; sie werden beim ersten Start nicht noch einmal vollständig in den Dokumentenordner kopiert.

Weitere passende Packs lassen sich später über die Dateien-App ergänzen. Bereits eingebaute Packs haben Vorrang vor einer zusätzlich importierten Kopie desselben Packs.

Bei beiden Varianten bleiben Spielstände und Mods im Dokumentenordner der iOS-App. Der Port-Export übernimmt keine Mac-Spielstände, Mods oder Kontodaten. Er überschreibt keine bestehende Zieldatei. Die Mac-Spielmodusfunktionen sind davon getrennt und verändern die Installation ausschließlich nach der entsprechenden ausdrücklichen Aktion.

## Einen iOS-Export erstellen

1. **sims.app** öffnen. Unter **Projekt** die kompatible Mac-Installation wählen oder für den späteren Dateien-Import **Nur Laufzeit exportieren** verwenden.
2. Für eingebaute Inhalte die Prüfung der lokalen `The Sims 4.app` abwarten. Der benachbarte Ordner `The Sims 4 Packs` wird erkannt; für den Port-Export ist auch ein anderer Pack-Pfad wählbar.
3. Unter **Inhalte** die gewünschten gültigen Packs auswählen. Das Grundspiel wird bei einem vollständigen Export immer übernommen.
4. Unter **Export** die gewünschte Variante und einen neuen Zielnamen mit `.zip` oder `.ipa` wählen. Beide enthalten dieselbe IPA-Struktur unter `Payload`; ZIP ist voreingestellt.
5. Das Ergebnis mit dem eigenen Signierungsverfahren signieren und auf dem Gerät installieren.
6. Beim kleinen Laufzeit-IPA die vollständigen Data-Dateien und gewünschten Pack-/Delta-Paare über die Dateien-App hinzufügen. Alle Kopiervorgänge abschließen und das Spiel anschließend vollständig neu starten.

Bei eingebauten Inhalten zeigt **Datenübernahme** die tatsächlich geprüften und kopierten Bytes samt Prozentwert und aktueller Datei. Beim Verpacken wächst die Anzeige mit den tatsächlich geschriebenen Archivbytes; die Gesamtdauer und Archivgröße bleiben unbekannt. Die anschließende Archivprüfung zeigt einen laufenden, unbestimmten Fortschritt. Der Verlauf erhält Phasenmeldungen, aber keine Meldung für jeden Kopierschritt.

Ein vorhandener gültiger iOS-Gerätebuild kann unter **Projekt** direkt als `.app` ausgewählt und unsigniert exportiert werden. Dabei bleibt sein vorhandener Laufzeitstand erhalten.

## Neue DLCs automatisch erkennen

Zusätzliche lokale Pack-Ordner werden am Mac und beim Start der iOS-App automatisch erkannt. Es muss dafür keine vollständige Dateiliste jedes zusätzlichen Packs von Hand eingebaut werden. Die enthaltene Spielversion muss die Pack-ID kennen; vollständiges Pack und Delta müssen zueinander und zur Grundspielversion passen.

Die **113 bereits vollständig erfassten Packs** des mitgelieferten Bestands behalten ihre exakten Inventar- und Metadatenprüfungen. Für weitere unterstützte Pack-IDs prüft die App Ordnerstruktur, Pflichtdateien, Versionsangaben und DBPF-Dateistruktur. Die Auswahl wird beim Export erneut gegen den zuvor geprüften Zustand abgeglichen. Fehler in einem bereits bekannten Pack werden nicht durch eine schwächere Prüfung übergangen.

Ungültige oder unvollständige Pack-Ordner bleiben mit ihrem Prüfgrund sichtbar und sind nicht auswählbar. Automatisch erkannte Packs werden als solche gekennzeichnet.

Die automatische Erkennung ersetzt kein Update der Spiel-Engine: Eine neuere erforderliche Grundspielversion oder eine unbekannte native Pack-ID benötigt ein aktualisiertes Port-Profil. Eine Strukturprüfung bestätigt außerdem keinen erfolgreichen Spieltest auf einem Gerät. Sammlungs- und Shopanzeigen zusätzlicher Packs hängen von den Produktmetadaten der enthaltenen Spielversion ab.

## Ordner in der Dateien-App

Die Pfade beginnen unter **Auf meinem iPhone/iPad → The Sims 4** beziehungsweise **On My iPhone/iPad → The Sims 4**. Die Ordnernamen müssen einschließlich ihrer Leerzeichen stimmen.

| Inhalt | Quelle am Mac | Ziel in der iOS-App |
|---|---|---|
| Grundspiel | `The Sims 4.app/Contents/Data` | `Data` |
| Vollständiges Pack, etwa EP01 | `The Sims 4 Packs/EP01` | `The Sims 4 Packs/EP01` |
| Passendes Pack-Update | `The Sims 4.app/Contents/Delta/EP01` | `Delta/EP01` |
| Eigene Mods | Eigener Mods-Ordner | `Electronic Arts/The Sims 4/Mods` |
| Eigene Spielstände | Eigener saves-Ordner | `Electronic Arts/The Sims 4/saves` |

Am Mac öffnet **Rechtsklick auf die Spiel-App → Paketinhalt zeigen** den Ordner `Contents`. Immer den vollständigen Inhalt übernehmen, nicht nochmals einen gleichnamigen Ordner darin anlegen. Pack und Delta müssen zusammenpassen. Nach einer Änderung die iOS-App vollständig schließen und erneut starten. Der deutsche Alias `Electronic Arts/Die Sims 4` verweist auf denselben Spielstandordner.

## Aktualisierungen der gesamten App

Der Updater verwendet stabile Releases aus einem **öffentlichen GitHub-Repository**. Neue Installationen sind mit **TheHandsomeShr3k/sims** verbunden. Eine andere gespeicherte Quelle bleibt erhalten; eine leere gespeicherte Adresse trennt die Update-Verbindung. Es werden keine Anmeldung, E-Mail-Adresse oder API-Schlüssel benötigt.

Automatische Prüfungen, automatisches Herunterladen und die Installation beim Beenden lassen sich getrennt einstellen. Diese drei Optionen sind standardmäßig eingeschaltet; die Prüfung erfolgt beim ersten Start beziehungsweise frühestens nach 24 Stunden. Eine Prüfung lässt sich auch ausdrücklich anstoßen.

Updates ersetzen die **gesamte sims.-App** einschließlich ihrer gebündelten Komponenten. Sie installieren keine einzelnen DLCs und ändern weder die Mac-Spielinstallation noch Spielstände. Die Installation wartet, bis laufende Exporte und Mac-Vorgänge beendet sind. Die bisherige App-Version bleibt als Sicherung erhalten.

Konfiguration, Release-Format und die Grenzen der Integritätsprüfung stehen in [README_UPDATES.md](README_UPDATES.md).

## Laufzeit und Integrität

Die Laufzeit **1.37** verbindet die bisherige iOS-Portierung mit der nativen Spielversion **1.130.60.1230**. Der Hauptprogrammcode, die geänderten Frameworks und die iOS-Metal-Bibliothek werden aus geprüften 1.130-Eingaben erzeugt. Die native Zuordnung für DLCs, UI, lokalen Namen und Eingabe wird gegen die tatsächlichen Programmbytes geprüft. Eine auf vier Bytes begrenzte Anpassung der Vollbild-Erkennung übernimmt die konfigurierte Auflösung und alle Grafikoptionen; die strikte native Ablehnung von Texturen mit Breite oder Höhe null bleibt bestehen. Die boba.-Dateien-App-Anleitung, die lokale Profilübernahme und die Bundle-ID bleiben Bestandteil des Ports. Ein vorhandenes lokales Profil wird beim Start nicht überschrieben.

Vor dem Spielstart passt 1.37 ausschließlich automatische UI-Standardeinstellungen an die logische Fensterhöhe an. Die ursprüngliche `Options.ini` wird vorher gesichert; alle anderen Werte und spätere manuelle Änderungen bleiben erhalten. Die Anleitung bleibt beim ersten Start einer Version und im Tastatur-Kontextmenü verfügbar. Die zusätzliche schwebende Fragezeichen-Schaltfläche entfällt.

Die Skalierung gilt auch für 11- und 13-Zoll-iPads: Sie verwendet die tatsächlichen UIKit-Punkte des Geräts. Eigene Tests decken Pro- und Air-Abmessungen, beide Startorientierungen und die Korrektur älterer automatischer Werte ab. Die Testmatrix und ihre Grenzen stehen in [CURRENT_STATUS.md](CURRENT_STATUS.md).

Die Port-Prüfung umfasst den unterstützten Programm-Fingerprint, `Default.ini`, das Laufzeitarchiv, die Grundspiel-Dateiliste und die Pack-Dateiliste. Pack-Dateigrößen, DBPF-Köpfe und die vollständigen Hashes kleiner Metadateien müssen passen. Große DBPF-Dateien werden anhand von Inventar, Dateigröße und Struktur geprüft; ihr gesamter Inhalt wird dabei nicht gehasht. Für `UI.package` werden die geprüfte Original- und Offline-Variante nur mit ihrem vollständigen SHA-256 akzeptiert.

Große Inhalte werden nach Möglichkeit per APFS-Dateiklon übernommen. Andernfalls wird der zusätzliche Kopierbedarf berücksichtigt. Das Archiv wird vor seiner Ausgabe geprüft; Abbruch und Fehler entfernen die temporären Dateien. Die 113 vollständig erfassten Packs samt Updates umfassen etwa **62,92 GB**, das Grundspiel weitere **20,86 GB**. Die tatsächliche Archivgröße hängt von der Kompression ab.

## Quellcode bauen

```sh
swift test --disable-sandbox
zsh scripts/build-app.sh
```

Das Ergebnis liegt unter **`dist/sims.app`**. Der Neubau benötigt Xcode mit dem passenden macOS-SDK. Das Ergebnis ist lokal **ad-hoc signiert und nicht notarisiert**.

`ProfileAssets/Sims4` enthält das vorbereitete Port-Profil. `ResourceAssets/MacModes` liefert den eigenständigen Mac-Controller und dessen Ressourcen; `ResourceAssets/Brand` enthält Schrift, Wortmarke und Schriftlizenz. Persönliche Installationsprofile, Spielstände und Sicherungen gehören nicht zu diesen Bundle-Ressourcen.

Bei Änderungen am Python-Controller zuerst `bash scripts/build-controller.sh` ausführen und danach die App bauen. Die festgelegten Build-Abhängigkeiten, Offline-Optionen und Laufzeitprüfung sind in [scripts/controller-runtime/README.md](scripts/controller-runtime/README.md) dokumentiert.

Die Kompatibilitätsbibliothek lässt sich separat mit `python3 RuntimeSource/build-runtime.py` erstellen. `scripts/prepare-sims-profile.py --help` beschreibt den anschließenden Profilbau aus der eingefrorenen Basis, der neu gebauten Bibliothek und der passenden lokalen Mac-Installation. Diese Werkzeuge lesen ihre Eingaben und schreiben ihre eigenen Ausgaben.

Die UI-Skalierung lässt sich mit `python3 RuntimeSource/test-ui-scale.py` prüfen. Für die tatsächlichen UIKit-Maße der vier aktuellen Pro-/Air-iPad-Größen gibt es zusätzlich einen kleinen Simulator-Test:

```sh
python3 RuntimeSource/test-ipad-ui-scale.py \
  --runtime com.apple.CoreSimulator.SimRuntime.iOS-27-2 \
  --output .build/ipad-ui-scale/results.json
```

Der angegebene Simulator muss installiert sein. Der Test legt eigene temporäre Simulatorgeräte an und entfernt sie anschließend; vorhandene Geräte bleiben erhalten. Er prüft den Skalierungs-Startcode und die logischen Bildschirmmaße, nicht das native Spiel.

## Prüfstand

Für 1.35 bestanden Swift-Tests einschließlich der Fortschritts- und Abbruchfälle, **858 Assertions** zur Datenvalidierung, **1.434** zur Pack-Erkennung und **1.442** zur Inhalts-Laufzeit sowie Tests der lokalen Profil-Übernahme. Die native ABI wird zusätzlich gegen die tatsächlichen 1.130-Programmbytes geprüft. Diese Prüfungen bestätigen noch keinen vollständigen Spieltest auf dem Gerät.

Für **1.35** wurde ein vollständiger Exportplan mit **113 von 113 Packs**, **5.937 Inhaltsdateien** und **83.838.383.695 Quellbytes** geprüft. Das finale unsignierte IPA umfasst rund **81,6 GB**, bestand die Archiv- und CRC-Prüfung und wurde privat in Google Drive hochgeladen. Auf einem iPhone wurden **113 Packs** als gültig gemessen. Mit dem ursprünglichen Wert `WindowedFullScreen=1` erschien beim ersten Start die boba.-Anleitung; beim zweiten Start öffnete sich das Hauptmenü von **1.130.60.1230**, ohne die Anleitung erneut automatisch einzublenden. Ein Orientierungstest umfasst elf Simulatorfälle.

Der Swift-Prüflauf für die gemeinsame App umfasst auch gezielte Tests für Reihenfolge, Abbruch und unbekannte Archivgröße. Hinzu kommen Controller- und Dateitransaktionstests mit temporären APFS-Spielattrappen sowie **63 Collection-Fälle für 1.130 mit ASan/UBSan**. Den abschließenden Prüfstand und die separat durchgeführten Spieltests dokumentiert [CURRENT_STATUS.md](CURRENT_STATUS.md).

Für **1.130** wurde der Online-Patch bis zum Hauptmenü mit 113 gültigen Packs und 113 bestätigten Collection-Einträgen geprüft. Galerie und ein geladener Spielstand sind damit noch nicht bestätigt. Die Port-Inhaltsprüfung bleibt vom Mac-Moduswechsel unabhängig.

Automatisierte Paket- und Dateiprüfungen und das erreichte Hauptmenü ersetzen keinen Spieltest. Gameplay, Eingabe, Laden, Speichern und erneutes Laden sind noch nicht vollständig geprüft. Für **1.37** bestehen die 16 UI-Einstellungstests, die 1.442 Laufzeit-Assertions und die 93 nativen Prüfstellen mit 54 Profil-Slots; der Build ist ohne Warnungen. Der aktuelle Auslieferungsstand steht in [CURRENT_STATUS.md](CURRENT_STATUS.md).

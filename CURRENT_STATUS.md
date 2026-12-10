# sims. — aktueller Stand

App **0.5.0, Build 9** für macOS 14 oder neuer auf Apple Silicon. Mac-Kompatibilitätsprofile: **1.130.60.1230** und **1.129.39.1230**. Das iOS-Port-Profil mit Laufzeit **1.38** ist für **1.130.60.1230** vorbereitet. Laufzeit 1.37 ist auf dem iPhone installiert; die Übernahme des korrigierten Skalierungswerts 179 ist bestätigt. Der Nutzer hat bestätigt, dass der zuvor abgeschnittene CAS-Dialog vollständig sichtbar ist. Der vollständige Export und der iPhone-Start von 1.35 bis zum Hauptmenü sind geprüft; das unsignierte IPA wurde privat in Google Drive ausgeliefert. Ein vollständiger Spieltest einschließlich Speichern und erneutem Laden ist noch offen.

## Companion-Funktionen in 0.5.0 / 1.38

Implementiert: Speicherverwaltung für registrierte Exporte, eigene temporäre Dateien, alte Update-Builds und ältere Sicherungen; manuelle und automatische Spielstandsicherung vor Mac-Moduswechseln und App-Updates durch sims.; Wiederherstellung mit zusätzlicher Sicherung; Mac↔Gerät-Spielstandvergleich und Übertragung einzelner Haushalte; Geräteübersicht; separate iPhone-/iPad-Größen und Touch-Einstellungen; Mac-Offline-Katalogreparatur sowie gezielter Bildschirm-/Touch-Reset.

Geräteimporte werden zuerst in einen getrennten Eingang kopiert und zurückgelesen. Erst danach wird die Fertigmeldung übertragen. Die Laufzeit prüft Quell- und Ziel-Prüfsummen und tauscht den vorbereiteten Spielstandordner atomar aus. Der bisherige Ordner bleibt auf dem Gerät als Sicherung erhalten. Ein Konflikt verändert keine Spielstände und verhindert den normalen Spielstart nicht. Der Import wird beim nächsten Spielstart verarbeitet. Gespeicherte Einstellungen werden in neue Exporte eingebettet; für bestehende Geräte gibt es eine gesonderte Übertragung.

65 Swift-Tests, zehn neue Foundation-Laufzeittests mit ASan/UBSan, 16 bestehende Skalierungstests, 1.442 Laufzeit-Assertions je stat-Variante und 93 native Prüfstellen bestehen. Die Mac-Modelltests bestehen auf Deutsch und Englisch einschließlich fehlgeschlagener Sicherung und der vollständigen Reparaturfolge Vorbereitung → Prüfung → Sicherung → Anwendung → Prüfung. Die Laufzeit kompiliert ohne Warnungen. Die Mac-Oberfläche wurde mit verbundenem iPhone geprüft: Gerät erkannt, Laufzeit gelesen, leere Spielstände korrekt verglichen; keine Übertragung ausgewählt und kein Spiel gestartet. Ein separater kleiner Verzeichnis-Rundlauf per Kabel stimmt bytegenau überein.

Der vollständige unsignierte Geräte-App-Build mit 113 Packs und den neuen Einstellungen wurde geprüft; eine zusätzliche große IPA wurde nicht angelegt. Ein vollständiger Spieltest einschließlich echter Haushaltsübertragung, Laden und Speichern bleibt offen. Ein echtes iPad wurde nicht angeschlossen. Die iPad-Größen sind durch die bestehenden UIKit-Proben und neue Einstellungsprüfungen abgedeckt.

Grenzen: Externe EA-Updates werden nicht vorab abgefangen. Gerätespeicher ist ein datierter Laufzeitmesswert. Die automatische Speicherbereinigung durchsucht keine fremden Projekte. Fehlende iOS-Spieldaten müssen aus einer passenden Installation erneut übertragen werden; die gezielte Katalogreparatur betrifft den Mac-Offline-Modus. Kein Cloud-Upload von Spielständen wurde eingerichtet.

## Geräteinstallation 1.38

Das vollständige App-Paket wurde separat mit dem vorhandenen Entwicklungszertifikat signiert. iOS hat das Update vor der Übernahme wegen fehlendem Gerätespeicher abgelehnt: 84.003.019.310 Bytes erforderlich, 36.068.040.836 Bytes einschließlich löschbarer Systemdaten verfügbar, 47.934.978.474 zusätzliche Bytes nötig. Die App-Liste bestätigt danach weiterhin Laufzeit 1.37. Das Spiel wurde nicht erneut geöffnet. Eine Neuinstallation nach gesonderter Freigabe oder mehr freier Gerätespeicher ist nötig, um 1.38 auf diesem Gerät zu nutzen.

## iPhone-Oberfläche in 1.37

Die zusätzliche schwebende Fragezeichen-Schaltfläche entfällt. Die Dateien-Anleitung bleibt beim ersten Start einer App-Version und über das Tastatur-Kontextmenü erreichbar.

Die automatische UI-Skalierung wird einmalig vor dem nativen Spielstart auf eine Referenzhöhe von mindestens 768 logischen UI-Einheiten eingestellt. Dazu werden ausschließlich die automatischen Standardwerte in `Options.ini` angepasst; die unveränderte Originaldatei wird als `Options.ini.porttoios-original` gesichert. Manuelle Skalierungswerte und spätere Änderungen bleiben erhalten. Renderauflösung, Retina-Ausgabe und Eingabekoordinaten werden nicht verändert. 16 Tests prüfen unter anderem Sicherung, Idempotenz, manuelle Werte, mehrdeutige Dateien und iPad-Abmessungen. Der iOS-Build ist ohne Warnungen; die 1.442 Laufzeit-Assertions sowie 93 native Prüfstellen und 54 Profil-Slots bestehen.

Die Berechnung verwendet die von UIKit gemeldeten logischen Punkte und keinen festen iPhone-Wert. Für iPads ergeben sich bei Standardanzeige folgende Werte; die Referenzfläche von 1024 × 768 UI-Einheiten passt damit im Querformat vollständig in die jeweilige Bildschirmgröße:

| iPad | Logische Punkte im Querformat | `uiscale` |
|---|---:|---:|
| Pro 11 Zoll (M5) | 1210 × 834 | 93 |
| Air 11 Zoll (M4) | 1180 × 820 | 94 |
| Pro 13 Zoll (M5) | 1376 × 1032 | 75 |
| Air 13 Zoll (M4) | 1366 × 1024 | 75 |
| Frühere Pro-11-Zoll-Abmessungen | 1194 × 834 | 93 |

Die Host-Prüfungen decken beide Startorientierungen, die ursprüngliche Pixelskalierungs-Korrektur auf iPads und den unveränderten Rendermaßstab ab. Der separate UIKit-Simulator-Test mit iOS 27.2 besteht für alle vier Pro-/Air-Modelle: Er verwendet den tatsächlichen Startcode für die Skalierung und misst die Geräteabmessungen. Die Prüfung gilt für die vollständige Bildschirmfläche im Querformat. Sie startet keine native Spielinstanz und ersetzt keinen Spieltest auf einem echten iPad. Die vorhandene Laufzeit 1.37 und die veröffentlichte Mac-App 0.4.4 enthalten bereits diese allgemeine Berechnung.

Für die Geräteinstallation kann PortCore das vollständige unsignierte App-Paket direkt erzeugen. Dieser Weg teilt Profil-, Inventar-, Datei- und Bundle-Prüfungen mit dem IPA-Export, berechnet aber den Platzbedarf ohne ZIP-Datei. Ein APFS-Klon vermeidet zusätzliche physische Kopien großer Spieldateien. Nur das Installationspaket wird separat signiert. 55 Swift-Tests bestehen, einschließlich des Vergleichs mit einem entpackten IPA, Abbruch, verändertem Quellbestand und Schutz bereits vorhandener Ausgaben. Die vollständige neue IPA wird später aktualisiert; der vorhandene private Drive-Stand ist 1.35.

## iOS-Port 1.130.60.1230

Der native 1.130-Hauptprogrammcode stammt aus dem geprüften Original und seinem dekodierten ARM64-Text. Die passende `Simulation.dylib`, Python-Bibliothek und sieben Erweiterungen werden separat für iOS vorbereitet. Für das Hauptprogramm wurden die Offline-, DLC-, UI-, Welcome- und Eingabeaufrufe an die geprüften 1.130-Stellen angepasst; die übrigen Programmbytes bleiben bei der Konvertierung erhalten. Abhängigkeiten, Bind-Ordinale, iOS-Plattform und Text-Identität werden für jede native Datei geprüft. Die 333 Metal-Module des neuen Spiels wurden für iOS neu kompiliert. `GraphicsRules.sgr` enthält wieder die zwei iOS-Mindestgrößenwerte 512 × 360.

Die statische Prüfung besteht mit 93 nativen Prüfstellen, 54 Profil-Slots und gültiger Simulation-Identität. Die neue Kompatibilitätsbibliothek kompiliert ohne Warnungen und besteht die dyld-Prüfung. Der vollständige Export mit 113 von 113 Packs, 5.937 Inhaltsdateien und 83.838.383.695 Quellbytes hat Komprimierung, Struktur- und CRC-Prüfung bestanden. Der rund 81,6 GB große vollständige Export wurde mit rund 101 MiB maximalem Arbeitsspeicher erzeugt. Das vollständige App-Paket wurde mit einem Entwicklungszertifikat auf einem iPhone installiert. Der native Start erreicht UIKit; beim Inhaltskatalog lieferte das Gerät unterschiedliche Zeitstempel über namens- und dateideskriptorbasierte Abfragen. Die Korrektur besteht beide Varianten im lokalen Test und erkennt auf dem iPhone alle 113 Packs; Inhaltsprüfung und Pfadvorbereitung sind erfolgreich. Die iOS-Anpassung erhält bei `WindowedFullScreen=1` die eingestellte Renderauflösung, statt den Desktop-Auto-Größenmarker 0 × 0 weiterzugeben. Genau vier native Programmbytes ändern sich; die Zurückweisung ungültiger Größen bleibt erhalten. Die Display-Pixelachsen folgen nun der Bildschirmorientierung. Mit wiederhergestellter ursprünglicher Vollbildoption erreicht das iPhone das Hauptmenü von 1.130.60.1230. Spielen, Speichern und erneutes Laden sind noch nicht geprüft. Das private Archiv in Google Drive soll unsigniert bleiben. Für die Installation wird ein APFS-Klon des App-Pakets signiert, keine zweite vollständige IPA erzeugt. Der alte 1.34-Port belegt keine Laufzeitfunktion für 1.130.

## Exportfortschritt und Starthilfe

Beim Zusammenstellen der Spieldaten zeigt die App übertragene Bytes, Gesamtgröße, Prozent und die aktuelle Datei. Beim Komprimieren zeigt sie die tatsächlich wachsende Archivgröße; für Schritte ohne bekannte Gesamtgröße bleibt die Anzeige unbestimmt.

Die iPhone-Starthilfe verwendet die Boba-Farben, Baloo-Schrift und Grafiken der Mac-App mit hellem und dunklem Erscheinungsbild. Sie öffnet sich automatisch nur beim ersten Start einer App-Version; über Hilfe bleibt sie manuell erreichbar. Eine fehlgeschlagene oder unsichtbare Präsentation darf den Gesehen-Marker nicht setzen. Die Zuordnung zum sichtbaren Spielfenster besteht den separaten Zwei-Fenster-Test; die sechs Präsentations- und Versionsprüfungen sind erfolgreich. Auf dem iPhone ist die neue Hilfe beim ersten Start sichtbar; beim zweiten Start bleibt sie geschlossen und das Spiel erreicht das Hauptmenü.

## Name und Offline-Darstellung

„Name im Spiel“ lässt sich pro Installationsprofil vor dem Mac-Moduswechsel oder dem IPA-/ZIP-Export speichern. Der Mac-Name wird mit der Vorbereitung verbunden; nach einer Änderung muss neu vorbereitet werden. Mac 1.130 übernimmt ihn im Offline-Modus, Online-Modi behalten den EA-Namen. Für Mac 1.129 zeigt die App die noch fehlende Unterstützung dieser Namensübergabe an.

Neue iOS-Installationen übernehmen den exportierten Anfangsnamen. Ein bereits auf dem Gerät vorhandenes lokales Profil wird nicht überschrieben. Ungespeicherte Eingaben verhindern Vorbereitung und Export mit einem versehentlich alten Namen.

Die Offline-Sammlung verwendet lokale DLC-Bilder und einen lokalen Dialog für vorhandene Kurzbeschreibungen. Fehlt ein Welcome-Foto, dient das Pack-Icon als Rückfall. Dafür ist kein zusätzlicher Schalter nötig. Dies ersetzt nicht die vollständige Online-Detailseite mit Store-Covern und Screenshots.

## Mac-Spielversion 1.130.60.1230

5 native und 17 UI-Prüfstellen schützen die Integration. Die 113 Produktzuordnungen wurden gegen die neue native Funktion bestätigt. Der gemessene Katalog enthält 113 vollständige Packs und 117 Delta-Packs.

Die Vorbereitung signiert einen temporären APFS-Klon und behält fünf Änderungsdateien für Online oder sechs für Offline. Offline kommt die gezielte Änderung einer Ressource in `UI.package` hinzu; alle anderen 1454 Ressourcen bleiben bytegleich. Die Originaldateien bleiben mit Inodes, Eigentümern und Metadaten wiederherstellbar. Es wird keine vollständige Spielkopie dauerhaft benötigt.

Eine neue Spielversionsnummer löst keinen automatischen Moduswechsel aus. Die App prüft die ausgewählten Dateien und zeigt konkrete Abweichungen. Alte vorbereitete Patchstände verhindern keine neue Vorbereitung; unbekannte oder beschädigte Dateien werden nicht stillschweigend überschrieben.

## Prüfung und Grenzen

Online wurden Anwendung, Wiederherstellung und erneute Anwendung mit gültiger Signatur geprüft. Der Start erreichte das Hauptmenü mit 113 gültigen Packs, 113 Produkten und 113 Collection-Einträgen. Der Nutzer bestätigte die Darstellung.

Der abschließende Offline-Test mit Revision `local-collection-1.130-20261210-v3` erfolgte über den gebündelten Controller. Er bestätigte 113 gültige Packs ohne ungültigen Eintrag, 113 Produkte und 113 Collection-Einträge ohne Adapterfehler. „Spieler“ war statt des Platzhalters sichtbar, ebenso die DLC-Bilder; der Nutzer bestätigte den Beschreibungstext. EA lief dabei nicht. Die Testprogramme wurden anschließend beendet; Offline blieb aktiv. Der erste Integrationstest hatte einen nicht akzeptierten Marker-Schlüssel aufgedeckt; die gemeinsame Namensvalidierung und ein Regressionstest beheben diese Ursache.

Für die veröffentlichte Laufzeit 1.35 bestanden 49 Swift-Tests sowie 858 Assertions zur Datenvalidierung, 1.434 zur Pack-Erkennung, 1.442 zur Inhalts-Laufzeit und die Tests der lokalen Profil-Übernahme. Für den bisher veröffentlichten Stand bestanden außerdem die Mac-Oberflächenregression auf Deutsch und Englisch, 89 bisherige Python-Controller-/Transaktionstests, 9 Tests des 1.130-Controllers, 5 Rekonstruktions- und 3 Artwork-Tests sowie 63 Collection- und 13 Profil-/Markerfälle mit ASan/UBSan. Der alte 1.34-Laufzeitexport ohne Spieldaten war 49.862.920 Bytes groß. Diese Ergebnisse werden nicht als 1.35-Gerätetest ausgegeben.

Galerie, Käufe und ein geladener Spielstand wurden beim Mac-Test nicht geprüft. Nicht jedes der 113 Packs wurde einzeln geöffnet. Für die iOS-Laufzeit 1.35 sind Laden, Speichern und erneutes Laden eines Spielstands noch offen; Start, Inhaltsprüfung und einmalige Starthilfe sind auf dem iPhone bestätigt. Die Mac-App ist ad-hoc signiert und nicht notarisiert.

## Updates

Neue Installationen verwenden direkt `TheHandsomeShr3k/sims`. Gespeicherte andere Quellen, ausgeschaltete Update-Optionen und ausdrücklich getrennte Verbindungen bleiben erhalten. Ein stabiles Release liefert das vollständige App-ZIP mit `sims-update.json`; ein Quellcode-Push allein aktualisiert keine installierte App. App-Updates ändern weder die aktive Spielinstallation noch Spielstände.

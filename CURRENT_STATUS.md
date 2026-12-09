# sims. — aktueller Stand

Stand: 9. Dezember 2026. App 0.4.1, Build 5, Laufzeit 1.33. Spielprofil 1.129.39.1230. macOS 14 oder neuer auf Apple Silicon.

## Moduscontroller

Die bisherige Fehlermeldung entstand, weil die installierte lokale Variante ohne ihren früheren Verwaltungsordner als Original geprüft wurde. Der Controller erkennt den ausdrücklich hinterlegten lokalen Build jetzt anhand der Hauptdatei, Versionsdateien, Signaturressourcen, des Helpers, des Katalogs und des Modusmarkers. Die Original-Fingerprintprüfung bleibt unverändert.

Die Oberfläche zeigt **Online · lokale Packs** mit **Originalsicherung fehlt**. Mit **Originalsicherung auswählen** lässt sich eine vollständige unveränderte Original-App derselben Version prüfen und in eine separate APFS-Sicherung übernehmen. Die ausgewählte Quelle und die installierte App werden beim Import nicht ersetzt. Danach kann die Verwaltung wieder vorbereiten, wechseln und das Original wiederherstellen.

Für die untersuchte Installation wurde keine vollständige Original-Sicherung gefunden. Geprüft wurden die alten Werkzeugordner, Programme, Papierkorb, Dokumente, Downloads, lokal sichtbares iCloud Drive und die eingebundenen Laufwerke. Relevante Archive enthielten keine Mac-Original-App. Time Machine hatte weder lokale Snapshots noch ein konfiguriertes Sicherungsziel. Der Moduswechsel bleibt dort gesperrt. Es wurde kein Spielmodus an der echten Installation geändert. Einzelne vorhandene Programm- oder Textsegmente ersetzen keine vollständige Original-App. Ohne Sicherung ist zunächst eine Reparatur der Installation über EA nötig; eine dabei installierte neuere Spielversion kann ein neues Kompatibilitätsprofil erfordern.

## Aktuelle Prüfungen

- **46 Swift-Tests in vier Suiten:** bestanden, einschließlich Port-Export und Update-Installation mit signierter Test-App.
- **65 Controller-Tests:** bestanden. Temporäre APFS-Spielattrappen decken Erkennung, Original-Import, Änderungen während des Imports, beschädigte Sicherungen, Sperren, Journale und atomaren Wechsel ab. Import → Restore → Validierung wurde ausgeführt; das Original kehrt zurück und der vorherige lokale Zustand bleibt erhalten.
- **UI-Modellprüfungen in DE und EN:** bestanden. Auswahl einer Sicherung verändert das aktive Installationsprofil nicht; laufende Vorgänge sperren Aktionen, Erfolg und Fehler lösen genau eine neue Statusprüfung aus.
- **Native Bedienprüfung:** Erkannter Modus, fehlende Sicherung und DE/EN sichtbar bestätigt. Der Auswahldialog arbeitet asynchron; Öffnen und Abbrechen wurden in einer separaten Testinstanz geprüft. Die echte Spielinstallation blieb unverändert.
- **Gebündelter Controller:** 46 native Laufzeitdateien und Quellcode-Provenienz geprüft. Der erfolgreiche Status wurde in der nativen App bestätigt; die isolierte CLI-Relokationsprüfung kennzeichnet ihre durch die Prozess-Sandbox blockierte Statusabfrage ausdrücklich als ausgelassen.
- **Datenschutzprüfung:** Keine geprüften persönlichen Pfade oder Schlüsselpräfixe im App-Paket gefunden.
- Die iOS-Laufzeit wurde für diesen Fix nicht verändert. Ihr bisheriger Prüfstand bleibt **115 Fälle / 3.684 Assertions** mit Sanitizern. Ein Test auf einem echten iOS-Gerät und ein vollständiger Export der rund 84 GB stehen weiterhin aus.

## Weitere Funktionen

Gemeinsame Sidebar, DE/EN, Mac-Profile, PortToIos mit eingebauten Inhalten oder nachträglichem Dateien-App-Import und GitHub-Updates sind enthalten. Beide iOS-Exportvarianten benötigen kompatible Mac-Spieldaten. Der bisherige Inhaltsprüflauf bestätigt 113 vollständige Packs samt Updates; weitere kompatible Pack-/Delta-Paare werden strukturell erkannt. Unbekannte Engine-Versionen und nicht unterstützte Pack-IDs brauchen ein neues Profil.

Die Pakete enthalten die vorbereitete iOS-Laufzeit mit angepassten Spielbinärdateien und bisherigen Spielressourcen sowie originales Mac-Textmaterial für die bestehenden Werkzeuge. Große Grundspiel-/DLC-Datenpakete, Spielstände, persönliche Installationsprofile und private Signierungsschlüssel sind nicht enthalten. Die Mac-App ist ad-hoc signiert und nicht notarisiert.

## English

Version 0.4.1 fixes recognition of the supported local Mac installation when its old management state is missing. Importing a complete, verified original app creates a managed backup without changing either input. All 46 Swift tests, 65 controller tests and the DE/EN UI-model checks passed. On the inspected installation, the original backup is absent, so mode switching remains unavailable until a matching original is provided or restored. No live game mode was changed. Runtime 1.33 remains unchanged; a physical iOS device test and full content export remain outstanding.

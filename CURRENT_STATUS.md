# sims. — aktueller Stand

Stand: 9. Dezember 2026. App 0.4.0, Build 4, Laufzeit 1.33. Unterstützte Spielversion: 1.129.39.1230. Plattform der Werkzeuge: macOS 14 oder neuer auf Apple Silicon.

| Bereich | Stand |
|---|---|
| Gemeinsame Oberfläche | Eingebaut und sichtbar geprüft; Sidebar, Sims-Farben und Kristall-Wortmarke. Kein Ladezeiten-Tab. |
| Sprachen | DE/EN in der Mac-App, unmittelbarer Wechsel geprüft. iOS-Einrichtungsanleitung folgt Deutsch/Englisch der Gerätesprache. |
| Datenschutz | Persönliche Buildpfade bereinigt, keine Kontoangaben in der Profiloberfläche. Keine persönlichen Namen, privaten Schlüssel oder persönlichen Benutzerpfade in den geprüften Paketen gefunden. |
| Port-Inhaltsprüfung | Profil passt; 113 vollständige Packs samt zugehörigen Updates erkannt. |
| IPA mit eingebauten Inhalten | Umsetzung vorhanden, synthetische Dateiinhalte bytegenau geprüft. Vollständiger Export der rund 84 GB nicht ausgeführt. |
| Dateien-App-Modus | Laufzeit 1.33 erfolgreich exportiert. Zum Spielen müssen kompatible Mac-Spieldaten und gewünschte Pack-/Delta-Paare importiert werden. |
| Neue DLCs | Kompatible zusätzliche Pack-/Delta-Paare werden erkannt. Unbekannte Engine-Versionen oder nicht unterstützte Pack-IDs benötigen ein neues Port-Profil. |
| Mac-Moduswechsel | Gesperrt: Der bestehende Controller erkennt die aktuell veränderte Hauptdatei der Installation nicht. Keine Mac-Modusänderung für die Bedienprüfung ausgeführt. |
| GitHub-Updater | Für die gesamte App implementiert. Öffentliche stabile Releases werden unterstützt; die Quelle wird erst nach Verknüpfung des Repositorys in der App aktiv. Öffentliche Quelle auf diesem Mac verbunden; echte Updateprüfung erkennt v0.4.0 als aktuell. Öffentlicher Mac-Download per SHA-256 bestätigt. Vollständiger Versionswechsel mit Neustart noch nicht live ausgeführt. |
| iOS-Gerät | Kein tatsächlicher Starttest auf einem iPhone oder iPad für Laufzeit 1.33. |
| Mac-Signierung | Ad-hoc, strenge Signaturprüfung bestanden; nicht notarisiert. |

## Prüfungen

- **46 Swift-Tests**, vier Testsuiten: bestanden.
- **115 Laufzeit-Testfälle, 3.684 Assertions**, inklusive Address-/Undefined-Behavior-Sanitizern: bestanden.
- **Mac-Bedienprüfung:** Sidebar, Sprachwechsel, Update-Bereich, Profile und Importanleitung geprüft.
- **Laufzeitexport:** 115 Dateien, 16 ARM64-iOS-Binärdateien, 49.861.480 Bytes; Archivstruktur und Signaturentfernung geprüft.
- **Mac-Release:** Archiv, Entpackung, Signatur und bytegenauer Vergleich bestanden; 115 Datei-/Linkeinträge mit vier enthaltenen Framework-Verknüpfungen.

## Veröffentlichte Release-Dateien

| Datei | Größe | Zweck |
|---|---:|---|
| `sims-0.4.0-macOS.zip` | 76.212.973 Bytes | Vollständige gebaute Mac-App. |
| `sims-Quellcode.zip` | 75.581.826 Bytes | Aktueller Quellstand mit benötigten Ressourcen, Tests und Buildskripten; ohne lokale Prüfprotokolle und Buildcaches. |
| `sims-update.json` | 1.188 Bytes | Update-Manifest für App 0.4.0 / Build 4 und das zugehörige Mac-App-Archiv. |

SHA-256 des Mac-App-Archivs: `5b0090d14cb46d160232bd08ca61737c49c81badd41163b450d1b2610454303e`.

SHA-256 des Quellcodearchivs: `2ac54c433a243201ff9588b200a0f27dd039d8a32c540bdaa6fc41a08079c559`.

Die Pakete enthalten die vorbereitete Sims-iOS-Laufzeit einschließlich angepasster Spielbinärdateien und bestehender Spielressourcen. Die Mac-Werkzeuge enthalten außerdem `native/mac-original-text.bin` als originales Mac-Backupmaterial. Große Grundspiel-/DLC-Datenpakete, Spielstände, persönliche Installationsprofile und private Signierungsschlüssel sind nicht enthalten. Der aktuelle Stand ist als öffentliches GitHub-Release v0.4.0 veröffentlicht. Die Update-Quelle wird nach Verknüpfung des öffentlichen Repositorys in der App aktiv.

## English summary

Current version: sims. 0.4.0, build 4, runtime 1.33, game profile 1.129.39.1230. The shared Mac interface and DE/EN switch were checked. All 46 Swift tests and 115 runtime cases with 3,684 assertions passed. The prepared archives match the current build and source.

Remaining work: resolve the blocked Mac mode switch for the modified executable, test runtime 1.33 on a physical iOS device, perform a complete live update to a newer version. The public source is configured on the tested Mac, its current-version check succeeded, and the public Mac download matched the release manifest. The packages include the prepared Sims runtime, existing game resources and original Mac backup material. The application uses an ad-hoc signature and is not notarized. This release is published in a public repository. Update checks become active after the repository is connected in the app.

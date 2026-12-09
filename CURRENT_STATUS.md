# sims. — aktueller Stand

App **0.4.2, Build 6** für macOS 14 oder neuer auf Apple Silicon. Mac-Kompatibilitätsprofile: **1.130.60.1230** und **1.129.39.1230**. Das iOS-Port-Profil mit Laufzeit **1.34** verwendet weiterhin Spielversion **1.129.39.1230**.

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

Bestanden: 47 Swift-Tests, Mac-Oberflächenregression auf Deutsch und Englisch, 89 bisherige Python-Controller-/Transaktionstests, 9 Tests des 1.130-Controllers, 5 Rekonstruktions- und 3 Artwork-Tests, 63 Collection- und 13 Profil-/Markerfälle mit ASan/UBSan. Die iOS-Laufzeitprüfungen umfassen 3684 Assertions; der Anfangsname ist zusätzlich mit einem eigenen Test abgesichert. Ein echter Laufzeitexport mit dem Namen „Profiltest“ wurde erstellt und geprüft (49.862.920 Bytes, keine eingebauten Spieldaten). Der verschobene Controller funktioniert ohne Python oder Xcode im Suchpfad; seine 46 nativen Komponenten sind geprüft.

Galerie, Käufe und ein geladener Spielstand wurden nicht getestet. Nicht jedes der 113 Packs wurde einzeln geöffnet. Die iOS-Laufzeit benötigt weiterhin einen Gerätetest und einen vollständigen Exporttest mit Spieldaten. Die Mac-App ist ad-hoc signiert und nicht notarisiert.

## Updates

Neue Installationen verwenden direkt `TheHandsomeShr3k/sims`. Gespeicherte andere Quellen, ausgeschaltete Update-Optionen und ausdrücklich getrennte Verbindungen bleiben erhalten. Ein stabiles Release liefert das vollständige App-ZIP mit `sims-update.json`; ein Quellcode-Push allein aktualisiert keine installierte App. App-Updates ändern weder die aktive Spielinstallation noch Spielstände.

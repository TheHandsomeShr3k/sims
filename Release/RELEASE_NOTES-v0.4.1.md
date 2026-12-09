# sims. 0.4.1

Der Moduscontroller erkennt eine unterstützte lokale Installation auch dann, wenn ihr früherer Verwaltungsordner fehlt. Statt einer irreführenden Meldung zur Spielversion zeigt die App den erkannten Spielmodus und die fehlende Originalsicherung an.

- Neue Aktion **Originalsicherung auswählen**: Eine vollständige Original-App derselben Version wird geprüft und als separate APFS-Sicherung übernommen. Die ausgewählte Quelle und die installierte Spiel-App bleiben erhalten.
- Nach erfolgreicher Übernahme lassen sich Spielmodi wieder vorbereiten und wechseln. Ohne geprüfte Originalsicherung bleibt der Wechsel gesperrt.
- Asynchroner Auswahldialog: Öffnen und Abbrechen in einer eigenen Testinstanz geprüft.
- DE/EN-Anleitung zur Wiederanbindung und zur fehlenden Sicherung. Fehlende Sicherungen in bestehenden Verwaltungsdaten werden ebenfalls als Fehler angezeigt.
- Der mitgelieferte Controller wird aus dem korrigierten Quellcode neu gebaut; Buildskript, festgelegte Abhängigkeiten und isolierte Tests sind enthalten.

App 0.4.1, Build 5. macOS 14 oder neuer, Apple Silicon. Port-Laufzeit 1.33 und Spielprofil 1.129.39.1230.

**Prüfungen:** 46 Swift-Tests und 65 Controller-Tests bestanden. Der Controller-Prüflauf umfasst einen tatsächlichen APFS-Import-/Restore-Zyklus mit temporären Spielattrappen.

Ein erfolgreicher Test mit temporären Spielattrappen ersetzt keinen tatsächlichen Spielstart. Auf der geprüften Installation fehlt die frühere vollständige Originalsicherung; deshalb wurde dort kein Moduswechsel ausgeführt. Eine vorhandene vollständige Original-App derselben Version kann importiert werden. Ohne Sicherung ist zunächst eine Reparatur über EA nötig; eine dabei installierte neuere Spielversion kann ein neues Kompatibilitätsprofil erfordern.

Die App ist ad-hoc signiert und nicht notarisiert. Die Pakete enthalten weiterhin die vorbereitete iOS-Laufzeit und die bisherigen Spielressourcen; große Grundspiel-/DLC-Datenpakete und persönliche Spielstände sind nicht enthalten.

## English

The Mac mode controller now recognizes the supported local installation when its old management state is missing. It displays the recognized mode and explains the missing original backup. A new original-app import verifies and clones a complete matching original into managed storage without replacing either input. Mode switching remains unavailable until a verified original backup exists. The bundled controller has been rebuilt, and the recovery guidance is available in German and English.

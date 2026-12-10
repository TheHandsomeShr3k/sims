# sims. 0.5.0 · Build 9 · Laufzeit 1.38

Spielstände, Geräte, Bildschirm & Touch, Speicher und Reparatur sind jetzt eigene Bereiche im Boba-Stil.

- Spielstände sichern und wiederherstellen, mit automatischer Sicherung vor Mac-Moduswechseln und App-Updates durch sims.
- Mac↔iPhone/iPad übertragen: Haushalte mit Datum und Konfliktanzeige auswählen; Prüfsummen, Zielsicherung und atomare Übernahme beim nächsten Geräte-Spielstart schützen den vorherigen Stand.
- Verbundenes Gerät, installierte Laufzeit, datierten freien Gerätespeicher und letzte bestätigte Übertragung anzeigen.
- UI-Größe getrennt für iPhone/iPad sowie Scroll-Empfindlichkeit, Rechtsklick-Haltedauer, Zoom und Kameradrehung vor Export einstellen oder an das Gerät senden. Die bisherige automatische Skalierung bleibt Standard.
- Registrierte Exporte, eigene temporäre Dateien, alte Update-Builds und ältere Sicherungen gezielt aufräumen. Anzeige tatsächlich gemessener Speicheränderung; die neueste Sicherung bleibt geschützt.
- Mac-Offline-Katalog prüfen und wiederherstellen; Bildschirm- und Touch-Einstellungen separat zurücksetzen.

Geprüft: 65 Swift-Tests, zehn neue Laufzeittests mit ASan/UBSan, 16 Skalierungstests, 1.442 Assertions je Laufzeitvariante, 93 native Prüfstellen und 54 Profil-Slots. Mac-Modelltests auf Deutsch und Englisch, reale Geräteerkennung, Dateitransfer-Rundlauf und vollständiger Geräte-App-Build mit 113 Packs bestanden.

Gerätezugriff benötigt Xcode, ein vertrautes Gerät und Entwicklermodus. Externe EA-Updates werden nicht abgefangen. Fehlende iOS-Spieldateien müssen aus einer passenden Installation erneut übertragen werden. Echte Haushaltsübertragung mit anschließendem Spielen/Speichern und ein Spieltest auf einem echten iPad bleiben offen. Die große private Cloud-IPA wird später aktualisiert. Die Mac-App ist ad-hoc signiert und nicht notarisiert.

Das vorbereitete iPhone-Update wurde von iOS wegen rund 48 GB zusätzlich benötigtem Gerätespeicher abgelehnt. Auf dem Testgerät bleibt deshalb 1.37 installiert; die neue Laufzeit 1.38 ist im Mac-Release und in neuen Exporten enthalten.

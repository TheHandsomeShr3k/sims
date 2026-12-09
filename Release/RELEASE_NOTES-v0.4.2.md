# sims. 0.4.2

Unterstützung für die native Mac-Spielversion 1.130.60.1230. Das bisherige Mac-Profil für 1.129.39.1230 bleibt erhalten.

- Lokalen Spielnamen vor einem Offline-Moduswechsel oder dem IPA-/ZIP-Bau festlegen. Online-Modi verwenden weiterhin den EA-Namen. Bereits gespeicherte lokale Profile auf dem iPhone oder iPad behalten ihren Namen.
- Offline-Darstellung der lokalen DLCs mit Bildern und Beschreibungen.
- Die neue Mac-Vorbereitung behält nur die benötigten Änderungsdateien. Originaldateien bleiben für die Wiederherstellung erhalten; Transaktionsjournale verwenden Volume-UUIDs, damit ein Neustart die Wiederherstellung nicht durch geänderte Gerätenummern verhindert.
- Neue Installationen beziehen Updates direkt aus `TheHandsomeShr3k/sims`. Bestehende eigene Quellen und ausdrücklich getrennte Verbindungen bleiben erhalten.
- iOS-Laufzeit 1.34 übernimmt den vorbereiteten lokalen Namen und wiederholt eine während der Prüfung instabil gewordene Inhaltsmessung einmal mit allen Prüfungen.

Ein App-Update wechselt nicht automatisch den Spielmodus. Eine neue Spielversionsnummer löst ebenfalls keinen automatischen Profilwechsel aus.

Die iOS-Laufzeit verwendet weiterhin Spielversion 1.129.39.1230. Der aktuelle Umfang der Laufzeittests steht in `CURRENT_STATUS.md`. Die Mac-App ist ad-hoc signiert und nicht notarisiert.

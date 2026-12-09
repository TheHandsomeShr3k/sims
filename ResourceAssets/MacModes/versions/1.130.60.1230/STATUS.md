# Sims 4 1.130.60.1230 — Kompatibilitätsprofil

Revision `local-collection-1.130-20261210-v3`, integriert in sims. 0.4.2 (Build 6).

Die native ARM64-Integration enthält 5 native und 17 UI-Prüfstellen. Alle 113 ausgewählten Produktzuordnungen sind gegen die native Funktion geprüft. Der Katalog erfasst 113 vollständige und 117 Delta-Packs. Der gebündelte Controller erstellt einen signierten temporären APFS-Klon und behält fünf Änderungsdateien für Online oder sechs für Offline. Original-Inodes und Metadaten bleiben wiederherstellbar; Journal-Identitäten verwenden die Volume-UUID.

Offline übernimmt den vorab gewählten Spielnamen aus dem geprüften Modusmarker. Die lokale Sammlung lädt Welcome-Fotos mit Pack-Icon als Rückfall und zeigt vorhandene Kurzbeschreibungen in einem lokalen Dialog. `UI.package` erhält nur eine geänderte Store-Ressource; die übrigen 1454 Ressourcen bleiben bytegleich. Online behält den EA-Namen und die ursprüngliche UI-Datei.

Online wurde bis zum Hauptmenü mit 113 gültigen Packs und 113 Collection-Einträgen getestet. Im finalen Offline-Lauf wurden derselbe Katalog, der sichtbare Name „Spieler“ und DLC-Bilder bestätigt; der Nutzer bestätigte den Beschreibungstext. Es lief kein EA-Prozess. Die erste Namensintegration scheiterte am bisherigen Marker-Schema; Revision v3 behebt dies mit gemeinsamem Validator und Tests des echten Pfad-Setups.

Bestanden: 63 Collection-Fälle und 13 Profil-/Markerfälle mit ASan/UBSan, 5 Rekonstruktions-, 3 Artwork- und 9 Controller-Tests sowie die bestehenden 89 Python-Tests. Der gebündelte Controller wurde auch verschoben und ohne System-Python geprüft. Die App besteht 47 Swift-Tests sowie die Oberflächenregression auf Deutsch und Englisch.

Keine Prüfung von Galerie, Käufen oder geladenen Spielständen; nicht alle Packs wurden einzeln geöffnet. Eine neue Versionsnummer allein verändert kein aktives Profil automatisch. Das bisherige Profil 1.129.39.1230 bleibt erhalten.

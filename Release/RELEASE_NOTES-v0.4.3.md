# sims. 0.4.3 · Build 7 — Release-Notizen

## Neu

- PortToIos bereitet die iOS-Laufzeit 1.35 für **The Sims 4 1.130.60.1230** vor. Hauptprogramm, Simulation, Python-Bibliothek und sieben Erweiterungen stammen aus geprüften 1.130-Eingaben. Die 333 Metal-Module wurden für iOS neu kompiliert.
- DLC-, UI-, Offline-, Eingabe- und lokale Profilpfade verwenden die geprüften 1.130-Adressen. `UI.package` kann in der Original- und der Offline-Variante nur mit dem jeweils vollständigen SHA-256 importiert werden.
- Der vollständige Exportplan erkennt **113 von 113 Packs**, **5.937 Inhaltsdateien** und **83.838.383.695 Quellbytes**. Der Mac-Modus für 1.130 und die Unterstützung für 1.129 bleiben erhalten.
- Große Dateien werden mit begrenzten temporären Lesepuffern geprüft. Dadurch wächst der Arbeitsspeicher beim vollständigen Export nicht mit der Menge der gelesenen Spieldaten.
- Der Mac-Export zeigt während der Datenübernahme echte Bytes, Prozentwert und aktuelle Datei. Beim Verpacken zeigt er die geschriebenen Archivbytes ohne geschätzte Gesamtgröße; die Archivprüfung bleibt unbestimmt. Fortschrittstakte füllen den Verlauf nicht.
- Die boba.-Dateien-Anleitung erscheint auf dem iPhone einmal pro Laufzeitversion oder Anleitung-Update automatisch. Über **Hilfe zu Dateien & Inhalten** bleibt sie manuell erreichbar.
- Eine auf vier Bytes begrenzte Anpassung der Vollbild-Erkennung übernimmt die konfigurierte Auflösung und alle Grafikoptionen. Die strikte native Ablehnung von Texturen mit Breite oder Höhe null bleibt bestehen.

## Geprüft

- Swift-Tests einschließlich der Fortschritts-, Reihenfolge- und Abbruchfälle, 858 Assertions zur Datenvalidierung, 1.434 zur Pack-Erkennung und 1.442 zur Inhalts-Laufzeit sowie Tests der lokalen Profil-Übernahme bestanden.
- Die vorbereiteten nativen 1.130-Dateien wurden einzeln auf iOS-Plattform, Programmidentität, Bind-Ordinale und `dyld_info -validate_only` geprüft. Alle 93 nativen Prüfstellen, 54 Profil-Slots und die Simulation-Identität passen; der finale Runtime-Build besteht ohne Compilerwarnungen.
- Der Speichertest verarbeitet 512 MiB bei rund 8 MiB Spitzenbedarf. Die vollständige Datenübernahme von 83,8 GB bleibt ebenfalls bei begrenztem Speicherverbrauch.
- Das vollständige **unsignierte IPA** umfasst rund **81,6 GB**. Der ursprüngliche Export bestand die Archiv- und CRC-Prüfung; die finalen kleinen Laufzeit- und Brand-Änderungen werden anschließend erneut geprüft. Auf einem installierten iPhone wurden **113 Packs** als gültig gemessen.
- Mit `WindowedFullScreen=1` erschien beim ersten iPhone-Start die boba.-Anleitung. Beim zweiten Start wurde das Hauptmenü von **1.130.60.1230** erreicht, ohne die Anleitung erneut automatisch einzublenden. Elf Simulatorfälle prüfen den Orientierungspfad. Die finale Mac-App **0.4.3 Build 7** wurde gebaut und mit `codesign --verify --deep --strict` geprüft.

## Prüfgrenzen und private IPA

- Gameplay, Eingabe, Laden, Speichern und erneutes Laden auf dem iPhone wurden noch nicht geprüft; das erreichte Hauptmenü ist kein vollständiger Spieltest.
- Das **unsignierte** IPA wird getrennt vom öffentlichen Mac-App-Release privat über Google Drive geliefert. Der Upload ist noch nicht bestätigt; das IPA ist kein öffentliches GitHub-Release-Asset.

Die private iOS-Archivlieferung und die weitere Spielprüfung sind vom Mac-App-Release getrennt.

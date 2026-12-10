# sims. 0.4.4 · Build 8

Die iOS-Laufzeit 1.37 entfernt die zusätzliche schwebende Fragezeichen-Schaltfläche und korrigiert die automatischen UI-Standardeinstellungen für die Bildschirmhöhe im Querformat. Die ursprüngliche Optionsdatei wird gesichert; manuelle Skalierungswerte und spätere Änderungen bleiben erhalten. Die Dateien-Anleitung bleibt beim ersten Start einer Version und im Tastatur-Kontextmenü erreichbar.

PortCore kann das vollständige App-Paket für eine Geräteinstallation ohne zusätzliche IPA-Datei erzeugen. Profil-, Inventar-, Datei- und Bundle-Prüfungen werden mit dem bisherigen Export geteilt. Der Speicherbedarf wird für die gewählte Ausgabe berechnet, und vorhandene Ziele werden nicht überschrieben. Das ausgegebene App-Paket ist unsigniert; ein Entwicklungszertifikat wird erst separat für die Installation verwendet.

Prüfungen: 55 Swift-Tests, 14 Tests für die UI-Einstellungsübernahme, 1.442 Laufzeit-Assertions sowie 93 native Prüfstellen mit 54 Profil-Slots bestanden. Die iOS-Laufzeit kompiliert ohne Warnungen. Mac-App und Update-Archiv sind gebaut und auf Signatur, vollständigen Inhalt und Hashes geprüft.

Laufzeit 1.37 ist auf dem iPhone installiert; die Übernahme der korrigierten Skalierung und 113 gültige Packs sind bestätigt. Der Nutzer hat bestätigt, dass der zuvor abgeschnittene CAS-Dialog vollständig sichtbar ist. Das vorhandene private, unsignierte Drive-IPA enthält weiterhin Laufzeit 1.35; die vollständige neue IPA wird später aktualisiert. Gameplay, Speichern und erneutes Laden sind noch nicht vollständig geprüft. Die Mac-App ist ad-hoc signiert und nicht notarisiert.

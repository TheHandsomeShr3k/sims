# Lokaler Spielname und Offline-Darstellung

## Gewünschtes Verhalten

Wer ein lokales Sims-Profil verwendet, kann den im Spiel angezeigten Namen vor einem Mac-Moduswechsel oder dem IPA-/ZIP-Bau in der App eingeben. DLC-Bilder und Beschreibungen gehören automatisch zur Offline-Darstellung und benötigen keinen zusätzlichen Schalter.

## Akzeptanz

- Ein bestehendes Installationsprofil ohne Namensfeld lädt weiterhin; als Vorgabe erscheint „Spieler“.
- Ein gültiger Name wird getrimmt, nach NFC normalisiert und pro Installationsprofil gespeichert. Er enthält 1–40 Unicode-Codepoints und keine Steuerzeichen, Formatzeichen oder isolierten Surrogate.
- Bei `offline-local` muss die angewendete Vorbereitung genau zum gewählten Namen gehören. Ein geänderter Name darf keine ältere Vorbereitung unbemerkt wiederverwenden.
- Bei Online-Modi bleibt der von EA bereitgestellte Name maßgeblich.
- Der IPA-/ZIP-Export übernimmt den Namen aus dem bestätigten Bauplan. Ein Namenswechsel macht den bisherigen Plan ungültig.
- Eine neue iOS-Installation verwendet diese Vorgabe. Ein bereits auf dem Gerät gespeichertes lokales Profil wird nicht überschrieben.
- Das Bearbeiten oder Abbrechen der Eingabe verändert weder die aktive Spielinstallation noch einen bereits exportierten Build.
- Fehler bei Eingabe, Vorbereitung oder Export werden angezeigt; ein Erfolg darf erst nach überprüfter Übergabe gemeldet werden.

## Daten und Übergabe

| Eigenschaft | Typ | Bedeutung |
| --- | --- | --- |
| `localDisplayName` | String | Gespeicherte Eingabe im Installationsprofil und im Bauplan |
| `display_name` | String | Gewählter Name im lokalen Mac-Modusmarker und Vorbereitungsbericht |
| `SimsLocalDisplayName` | String | Initialname in der Info.plist des exportierten iOS-Builds |

Die lokale CLI erhält den Namen als separates Argument `--display-name`; es gibt dafür keinen HTTP-Endpunkt und keine Shell-Auswertung. Der Name ist ausschließlich eine Anzeige und ersetzt keine Konto-ID oder Anmeldung.

## Abläufe

**Mac-Moduswechsel.** Eingaben sind Installationsprofil, Modus und lokaler Spielname. Die App prüft die Eingabe, erstellt eine namensgebundene Vorbereitung und wendet sie auf ausdrückliche Auswahl an. Ein ungültiger Name, fehlende Originaldaten oder eine abweichende Vorbereitung führt zu einer Fehlermeldung. Vor „Modus anwenden“ kann ohne Änderung am Spiel abgebrochen werden.

**IPA-/ZIP-Bau.** Eingaben sind Installationsprofil, lokaler Spielname, bestehende Inhaltsauswahl, Laufzeitprofil und Exportziel. Der Plan hält diese Auswahl fest; der Build schreibt den Namen in die App-Metadaten. Eine geänderte Auswahl oder ein Exportfehler veröffentlicht kein fertiges Archiv. Abbrechen beendet den bestehenden Exportablauf mit dessen Aufräumverhalten.

**Offline-DLC-Darstellung.** Die vorhandenen lokalen Packs liefern weiterhin die Inhaltsauswahl. Bilder und Beschreibungen müssen aus belegten lokalen Ressourcen oder einem vorbereiteten Katalog stammen. Die reine Pack-Anzahl belegt keine vollständige Darstellung; Bilder und Detailtexte werden gesondert geprüft.

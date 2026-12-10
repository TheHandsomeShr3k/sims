# Gesamt-App-Updates / Whole-app updates

**0.4.3 Build 7:** Die Mac-App wurde gebaut und mit `codesign --verify --deep --strict` geprüft. Auf dem iPhone sind 113 Packs gültig und das Hauptmenü wurde erreicht; Gameplay, Speichern und erneutes Laden sind noch nicht getestet. Das finale IPA wird vor der privaten Auslieferung erneut geprüft; der Drive-Upload ist noch nicht bestätigt.

## Deutsch

Bei einer neuen Installation ist das öffentliche Repository `TheHandsomeShr3k/sims` als Update-Quelle voreingestellt. Bereits gespeicherte andere Quellen bleiben erhalten. Die Quelle kann gewechselt oder durch Speichern einer leeren Adresse dauerhaft getrennt werden; dann stellt sims. keine Update-Anfragen. Es gibt keine Anmeldung und keine gespeicherten API-Schlüssel. Private Repositories werden nicht unterstützt.

Aus der eingestellten Quelle wird das neueste stabile GitHub-Release geprüft. Die drei Einstellungen sind anfangs eingeschaltet: automatisch prüfen, automatisch herunterladen und ein bereitgestelltes Update beim Beenden installieren. Automatische Prüfungen erfolgen beim Start, sofern die letzte erfolgreiche Prüfung mindestens 24 Stunden zurückliegt, und anschließend alle 24 Stunden. „Jetzt prüfen“ ist unabhängig davon verfügbar. Eine fehlende Quelle, ein fehlendes Release oder ein Fehler wird ausdrücklich angezeigt.

Ein Update ersetzt ausschließlich die gesamte Mac-App: Oberfläche, mitgelieferte Werkzeuge, iOS-Laufzeit, Profile und Fixes. Es aktualisiert keine separate Spielinstallation, heruntergeladenen DLCs oder bereits exportierten IPAs. Auch ein neues App-Release hebt eine Spielversionsgrenze nur dann auf, wenn es tatsächlich ein dafür geeignetes Profil enthält.

Der Export zeigt bei der Datenübernahme echte Bytes und Prozentwerte sowie die aktuelle Datei. Beim Verpacken zeigt er die bereits geschriebenen Archivbytes ohne erfundene Gesamtgröße; die Archivprüfung bleibt unbestimmt. Die iOS-Laufzeit zeigt die boba.-Dateien-Anleitung einmal pro Laufzeitversion oder Anleitung-Update automatisch. Über **Hilfe zu Dateien & Inhalten** lässt sie sich erneut öffnen. Ein App-Update ändert bereits exportierte IPAs nicht.

Der Download wird in einem eigenen privaten Ordner vorbereitet. Vor dem Entpacken werden SHA-256, Archivpfade, Größen und enthaltene relative Symlinks geprüft. Enthaltene Framework-Aliase wie `Python.framework/Versions/Current` sind zulässig; absolute Links, Ausbrüche, Linkzyklen und Archiveinträge unter einem Link werden abgewiesen. Danach werden App-ID, Version, Build, macOS-Mindestversion, Apple-Silicon-Programm, benötigte Komponenten und `codesign --verify --deep --strict` geprüft.

Beim Beenden startet ein lokal mitgelieferter Swift-Installer. Er wartet auf das tatsächliche Ende von sims. und verweigert den Austausch bei einer weiteren laufenden Instanz. Export und Mac-Vorgänge sperren den Installationsstart. Der Installer prüft Archiv und bereitgestellte Dateien erneut, kopiert die neue App neben die bisherige App und tauscht sie atomar aus. Die bisherige Version bleibt als Sicherung im gleichen Ordner. Schlägt die Prüfung nach dem Austausch fehl, versucht er die vorherige App wiederherzustellen. Ein Neustart öffnet die aktualisierte App. Installationsfehler werden beim nächsten Start angezeigt; ein weiterer automatischer Versuch wird pausiert.

Es gibt keine Rechteerhöhung und keine heruntergeladenen Shell-Skripte. Die App muss an einem beschreibbaren Ort liegen. Aktuelle Builds sind ad-hoc signiert: Die Signaturprüfung bestätigt die Paketkonsistenz, keine durch Apple bestätigte Herausgeberidentität. Die GitHub-Quelle ist deshalb die Vertrauensentscheidung; voreingestellt ist das offizielle Projekt-Repository, das geändert oder getrennt werden kann. SHA-256 schützt vor abweichenden Bytes; ein Angreifer mit Schreibrechten auf das gewählte Release könnte auch dessen Manifest ersetzen.

## English

New installations default to the public `TheHandsomeShr3k/sims` update repository. Previously saved custom sources remain selected. Users can change the source or persistently disconnect it by saving an empty address; a disconnected app makes no update requests. The updater does not use sign-in, email, API keys or private repositories.

It checks the latest stable release from the selected source. Automatic checks, automatic downloads and installation on quit are initially enabled and can each be changed. Launch checks run only when the last successful check is at least 24 hours old; a running app checks every 24 hours. Manual checks remain available. Missing releases, network failures and unconfigured sources are shown explicitly.

Updates replace the whole Mac application, including bundled tools, iOS runtime, compatibility profiles and fixes. They do not update a game installation, acquire DLCs or modify previously exported IPAs. Game-version compatibility still depends on the profiles actually shipped in the new release.

During export, the app shows actual bytes and percentage for copying game data, including the current file. Packaging shows bytes written without an estimated final archive size; verification remains indeterminate. The iOS runtime presents its boba. Files guide once per runtime version or guide update, and **Files & content help** can reopen it. The first iPhone launch showed the guide; the second reached the 1.130 main menu without showing it again automatically. Gameplay, save and reload remain untested. The final IPA is checked again before private delivery; Drive upload has not yet been confirmed.

The updater verifies checksums, safe archive paths, bounded contents, contained relative framework links, bundle identity, version, minimum macOS, arm64 support, required components and strict code-signature consistency. The local Swift helper waits for the application to quit, checks for other instances, revalidates the package and uses an atomic replacement with a retained backup and rollback. Active exports and Mac operations block installation. Failures are reported at the next launch and automatic retry pauses. Installation needs a writable application folder and never requests elevation or executes downloaded scripts.

Current builds use ad-hoc signatures. Those signatures establish bundle consistency, not a verified publisher identity. Trust comes from the selected repository, which defaults to the official project repository and can be changed or disconnected. SHA-256 cannot protect against an attacker who can replace both release assets and their manifest.

## Release contract

Publish a **stable**, non-draft GitHub release containing exactly one asset named `sims-update.json` and the complete application ZIP named by that manifest. The updater uses GitHub's `/repos/{owner}/{repo}/releases/latest` endpoint and fetches assets by their returned IDs with `Accept: application/octet-stream`. It never uses an arbitrary URL supplied in the manifest.

A manifest has this schema (replace the illustrative SHA-256 values with generated values):

```json
{
  "schema": 1,
  "version": "0.4.3",
  "build": 7,
  "bundleIdentifier": "dev.porttoios.mac",
  "minimumMacOS": "14.0",
  "architecture": "arm64",
  "asset": "sims-0.4.3-macOS.zip",
  "sha256": "<64 lowercase hex characters>",
  "components": {
    "app": "0.4.3",
    "runtime": "1.35",
    "profiles": "sha256:<profile inventory digest>",
    "tools": "sha256:<Mac controller digest>",
    "fixes": "1.35"
  },
  "requiredFiles": [
    "Contents/Info.plist",
    "Contents/MacOS/sims",
    "Contents/MacOS/SimsUpdateInstaller",
    "Contents/Resources/MacModes/controller/sims4_modes",
    "Contents/Resources/MacModes/profiles/1.129.39.1230-arm64.json",
    "Contents/Resources/MacModes/profiles/1.130.60.1230-arm64.json",
    "Contents/Resources/Sims4/profile.json",
    "Contents/Resources/Sims4/runtime.zip",
    "Contents/Resources/Sims4/SimsPackManifest.json"
  ]
}
```

The build must be greater than the installed build, and the version must not be lower. Version and minimum macOS use one to four numeric components. All five component keys are required. Required files must be regular files; the fixed app/helper/controller/Sims4 paths above and at least one MacModes profile are mandatory. The generator also includes brand assets and all bundled Mac profiles. Identity, version, build and minimum macOS must agree with `Info.plist`.

The ZIP must contain one `.app` root, use ordinary ZIP rather than ZIP64, contain at most 50,010 entries and expand to at most 4 GiB. Download size is limited to 1 GiB. Required metadata is bounded to 1 MiB; release JSON to 2 MiB. JSON uses UTF-8. GitHub's `sha256:` asset digest is checked whenever supplied and must agree with the manifest digest for the ZIP. A missing GitHub digest does not bypass the mandatory manifest ZIP digest.

## Preparing release assets locally

From the project directory, after building and packaging the app:

```sh
python3 scripts/make-update-release.py \
  --app dist/sims.app \
  --archive ../sims-0.4.3-macOS.zip \
  --output ../sims-release-metadata
```

This verifies the existing ZIP against every app file and relative link, checks signatures and arm64, checks the bundled profile/runtime hashes, then creates `sims-release-metadata/sims-update.json`. The ZIP and manifest must be uploaded to the **same** release. Nothing is published by this script. Existing manifests are not overwritten.

To create the app ZIP as well, omit `--archive` and use a new output directory:

```sh
python3 scripts/make-update-release.py --app dist/sims.app --output ../sims-new-release
```

The script derives version/build/minimum macOS from the built app and runtime version from its profile. It does not contain a repository URL, tokens, local user names or game content paths in the output manifest. The source archive is a separate download and must not be selected as the update asset.

## Validation and boundaries

The test suite includes fixture HTTP releases, missing/unstable releases, version and OS boundaries, hash mismatches, archive traversal, case collisions, contained and escaping framework links, interrupted or invalid installation plans, source/target changes, backup and rollback, parent-exit waiting and a genuine compiled/ad-hoc signed arm64 application fixture through the production installer. Tests operate on temporary fixture apps and do not replace the running app or launch the game.

The app's default source is the public project repository. Update delivery requires a stable release there with both assets described above. The app does not create repositories, publish releases or execute upstream source code.

Official API references:

- [GitHub: Get the latest release](https://docs.github.com/en/rest/releases/releases#get-the-latest-release)
- [GitHub: Get a release asset](https://docs.github.com/en/rest/releases/assets#get-a-release-asset)

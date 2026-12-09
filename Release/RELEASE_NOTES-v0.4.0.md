# sims. 0.4.0

Mac-App für macOS 14 oder neuer auf Apple Silicon. Build 4, Port-Laufzeit 1.33. Stand: 9. Dezember 2026. Öffentlich als GitHub-Release v0.4.0 veröffentlicht.

## Änderungen

- Gemeinsame Sidebar für Mac-Werkzeuge, PortToIos, Profile und Updates; neues Sims-Farbschema und Kristall-Wortmarke. Der Ladezeiten-Tab entfällt.
- DE/EN-Schalter für die Mac-Oberfläche. Die iOS-Einrichtungsanleitung unterstützt Deutsch und Englisch entsprechend der Gerätesprache.
- Zwei Exportwege: Spieldaten am Mac ins IPA übernehmen oder später über die Dateien-App importieren. Kompatible Mac-Spieldaten werden zum Spielen bei beiden Varianten benötigt.
- Automatische Erkennung zusätzlicher kompatibler Pack-/Delta-Paare innerhalb der unterstützten Spielversion 1.129.39.1230. Neue Engine-Versionen benötigen ein aktualisiertes Port-Profil.
- Gemeinsamer GitHub-Updater für App, Werkzeuge, Laufzeit, Profile und Fixes. Er prüft stabile öffentliche Releases und bereitet den vollständigen App-Austausch mit Sicherung und Wiederherstellung vor. Die Update-Quelle wird erst nach Verknüpfung des öffentlichen Repositorys in der App aktiv.
- Persönliche Buildpfade bereinigt, Kontoangaben aus der Profiloberfläche entfernt. Die Prüfung der ausgelieferten Pakete fand keine persönlichen Namen, privaten Schlüssel oder persönlichen Benutzerpfade.

## Geprüft

- 46 Swift-Tests in vier Testsuiten bestanden, einschließlich Export, Update-Installation, Sicherung und Wiederherstellung bei Fehlern.
- 115 Laufzeit-Testfälle mit 3.684 Assertions sowie Address-/Undefined-Behavior-Sanitizern bestanden.
- Gemeinsame Sidebar, unmittelbarer DE/EN-Wechsel, Update-Bereich, Profile und englische Importanleitung in der laufenden Mac-App geprüft.
- Laufzeitexport 1.33 geprüft: 115 Dateien, 16 ARM64-iOS-Binärdateien, 49.861.480 Bytes Archivgröße, keine eingebauten Grundspiel-/DLC-Datenpakete.
- Mac-Release-Archiv entpackt und bytegenau mit der gebauten App verglichen; interne Framework-Verknüpfungen und strenge Signaturprüfung bestanden.

## Aktuelle Grenzen

Der Mac-Moduscontroller erkennt die aktuell veränderte Hauptdatei der vorhandenen Installation nicht und sperrt den Moduswechsel. Die separate Port-Inhaltsprüfung erkennt das passende Profil und 113 vollständige Packs samt Updates.

Ein Starttest der Laufzeit 1.33 auf einem echten iPhone oder iPad steht aus. Der vollständige Export der rund 84 GB Spieldaten wurde nicht ausgeführt. Die laufende Mac-App ist mit dem öffentlichen Repository verbunden und erkennt v0.4.0 korrekt als aktuellen Stand. Der öffentliche Mac-Download wurde erneut geladen und per SHA-256 bestätigt. Ein vollständiger Versionswechsel über GitHub mit Beenden und Neustart wurde noch nicht live ausgeführt. Der Mac-Build ist ad-hoc signiert und nicht notarisiert.

## Paketinhalt

Das Mac-App-Paket und das Quellcodearchiv enthalten die vorbereitete Sims-iOS-Laufzeit mit angepassten Spielbinärdateien und vorhandenen Spielressourcen. Zusätzlich enthalten die Mac-Werkzeuge originales Mac-Backupmaterial in `native/mac-original-text.bin`. Die großen Grundspiel- und DLC-Datenpakete werden lokal bereitgestellt. Spielstände, persönliche Installationsprofile und private Signierungsschlüssel sind nicht Bestandteil der Pakete.

## English summary

sims. 0.4.0 combines Mac tools and PortToIos in a shared sidebar, adds a DE/EN switch, removes the loading-times tab and prepares whole-app GitHub updates. Both export modes require compatible Mac game data. This release is published in a public repository. Connect that repository in the app to enable updates. The running Mac app successfully recognized v0.4.0 as current, and the public download matched its SHA-256 manifest. A full live version replacement has not yet been performed.

46 Swift tests and 115 runtime cases with 3,684 assertions passed. The Mac interface and release archive were checked. Mac mode switching remains blocked for the currently modified game executable; the separate port check recognizes 113 complete packs. No physical iOS device test has been completed. The prepared packages include the adapted Sims runtime, existing game resources and original Mac backup material. The Mac application is ad-hoc signed, not notarized.

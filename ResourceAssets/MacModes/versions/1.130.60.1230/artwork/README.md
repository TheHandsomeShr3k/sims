# Offline-Collection-Artwork für 1.130.60.1230

`native130_artwork.patch(source, output, asset_root)` erzeugt eine **neue** `UI.package` aus der geprüften Originaldatei. `asset_root` ist dieses Verzeichnis. Der Aufrufer setzt die Ausgabe nur im temporären Signierklon an `Contents/Data/Client/UI.package` ein, und nur für `offline-local`. Die installierte Quelle bleibt unverändert.

## Identitäten

| Datei | SHA-256 |
|---|---|
| Originale 1.130 `UI.package` (181768726 Byte) | `f6b105ad6d8e63b10a8cca6d71f955b0afa927b64eef5169c6482ef16eab8ac7` |
| Originales 1.130 Store-GFX (281654 Byte) | `35c669883ab2708ee8e4a49ee75bbbfbc76d24ed50f583b169531cde565f8b8f` |
| `store-previous.gfx` (Beweisquelle) | `c0496eebababe9547ab29e255225b19904fe2a40a217d58c7e297e22b405e369` |
| `store-offline-artwork-info.gfx` (Patchressource) | `d31f3fbd6a0a81fea9a00948731e76387a8e29ed36587ef8f404084d10cf70f1` |
| Rekonstruiertes Store-GFX (285852 Byte) | `434dadc192dc3e79db25b20701f69443fb45773307a22540098aa52e289e6543` |
| Unsigned-Ausgabe `UI.package` | `3b7dea38cd15bd1d561d2229a6681b29a35ee15dd33311bfeb14052a12bdb28d` |

## Begrenzung des GFX-Patches

Zwischen der früheren Store-Quelle und der Patchressource ändern sich genau zwei von 1610 Methodenkörpern: `StoreSelectableBundleMessagePane.OnBundleClicked` (Methode 622, 191 → 2186 Codebytes; Stack 10 → 13, Locals 5 → 13) und `LoadImage` (Methode 625, 70 → 1858 Codebytes; Stack 5 → 8, Locals 2 → 9). Die Patchressource hängt 113 Integer an den Pool an; sie entsprechen exakt den 113 ProductIDs in der aktuellen `SCUIEntitlementGuards.inc`. Hinzu kommen fünf Strings (`SharedIcons`, `GetPackIcon`, `icon128`, `GetPackContentData`, `images`) und vier Multinames. Die vorhandenen Pool-Einträge bleiben Präfixe. Methoden- und Klassenmetadaten, alle anderen 1608 Methodenkörper und alle Exception-Tabellen sind identisch.

Die 1.130-Store-Quelle unterscheidet sich von der früheren Quelle nur in `StoreFeaturePage.FocusInput` (Methode 681, +13 Byte), `StoreMain.Show` (Methode 1117, +4 Byte) und vier Zeichen des Movie-Metadatenfelds (`Oct 14` → `Nov 10`). Die Rekonstruktion transplantiert diese aktuellen Methoden samt Metadaten in die Patchressource. Eine vollständige Byteprüfung stellt vor dem Bau fest, dass genau diese Änderungen die frühere Store-Quelle in die aktuelle 1.130-Quelle überführen.

Im DBPF-Index wird nur der 12-Byte-Locator der Store-Ressource `62ecc59a:00000000:5a079a2f9797da68` aktualisiert; das komprimierte neue GFX wird angehängt. Alle ursprünglichen Bytes außerhalb dieses Locators bleiben identisch, einschließlich der übrigen 1454 Ressourcen.

## Sichtbarer Umfang

Methode 625 versucht für eine erkannte lokale Collection-Kachel `GetPackContentData(packEnum).images[0]` als lokales Welcome-Foto; fehlt es, nutzt sie das lokale `icon128`-Pack-Icon. Methode 622 zeigt bei verfügbarer, lokalisierter `PackTuning.shortDescription` einen lokalen Infodialog mit dem bestehenden Kachelnamen. Die volle Exchange-Detailseite, Store-Cover, Screenshots und Online-Metadaten werden damit nicht bereitgestellt. Im finalen Mac-Lauf waren die DLC-Fotos sichtbar; der Nutzer bestätigte die Kurzbeschreibung. Nicht alle 113 Packs wurden einzeln geöffnet.

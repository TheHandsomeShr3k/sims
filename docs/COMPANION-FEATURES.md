# Companion features

## Accepted scope

The player can manage disposable app files, back up and restore saves, compare and transfer saves between Mac and a paired iOS device, inspect the device, configure display/touch preferences, and repair individual settings or the offline catalogue. The existing Boba appearance and German/English localization apply throughout.

## Contracts and acceptance

* Given a mode change or app-managed update, when it starts, a verified save snapshot must exist before mutation. An empty, nonexistent saves folder is reported as empty. A running game or failed backup prevents that operation, without changing the selected mode. External EA updates cannot be intercepted; this limitation is displayed.
* Given two save folders, comparison uses filenames, timestamps and SHA-256. Equal content is equal regardless of timestamps. Equal dates with different content are conflicts. The user chooses direction and individual slots; nothing is selected implicitly. Primary slots include their version history.
* Given a device upload, it is staged in a separate inbox. A ready manifest is sent last. The runtime validates hashes and the expected target inventory before atomically exchanging the saves directory at next launch. The previous directory is retained as a backup. A disconnect or changed target cannot replace live saves. Upload completion and confirmed application are distinct states.
* Given restore, the current folder is backed up and the replacement is checked before an atomic directory exchange. Cancellation before commit leaves the live folder unchanged. Links and paths outside the selected save root are rejected.
* Given an export, it includes the saved preferences. Display size defaults to automatic independently on iPhone/iPad. Explicit reset gets a new revision and applies once; normal launches preserve subsequent game settings. Touch preferences change scroll sensitivity, right-click hold delay, pinch zoom and rotation. Absolute touch targeting remains unchanged.
* Given device refresh, only physical paired devices are shown; unavailable properties say unavailable. Storage and runtime receipts include observation dates. No game is automatically launched by refresh.
* Given cleanup, only registered exports, owned temporary files and selected old backups are eligible. Exact paths/sizes are visible. A fresh identity check precedes deletion. Current backup, save roots, installation, Git/source and signing material are protected. Report allocated bytes removed and measured volume availability change separately.
* Given repair, diagnosis is read-only. Display/touch repair changes only those settings. Offline catalogue repair uses the existing verified preparation/apply flow and preserves the selected local name. Unknown native versions are reported, never guessed.

## Data

| Model | Fields |
|---|---|
| Preferences | schema: Int, revision: UUID, phoneSize/padSize: Double (0 = automatic; 0.75…1.2), sensitivity/zoom/rotation: Double (0.25…3), rightClick: Bool, holdSeconds: Double (0.3…1.5) |
| Save record | path: relative String, bytes: Int64, modified: Unix Double, sha256: hex String |
| Snapshot | id: UUID, date: Date, reason: String, records: [Save record], source: String |
| Transfer | schema: 1, id: UUID, expected: [Save record], incoming: [Save record] |
| Device receipt | transfer ID, outcome, date, freeBytes, runtime |

## Main and error courses

Select saves folder/device → inspect → compare → choose direction/slots → revalidate → backup → commit → verify/report. Cancel before commit performs no live mutation. Failure preserves snapshots and reports the recoverable path. Settings use a validated schema; invalid data never silently becomes a reset. Cleanup is explicit and never runs on a timer.

```mermaid
flowchart LR
  UI[Boba views] --> Model[Companion model]
  Model --> Saves[Save library and snapshots]
  Model --> Device[devicectl adapter]
  Model --> Storage[Owned artifact registry]
  Model --> Preferences[Validated preferences]
  Preferences --> Export[PortCore exporter]
  Device --> Inbox[Runtime inbox]
  Inbox --> Validate[Hash and target validation]
  Validate --> Swap[Atomic save swap and receipt]
```

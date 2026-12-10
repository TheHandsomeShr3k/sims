import Foundation
import Darwin

@main
struct MacModesUIRegression {
    @MainActor static func main() async throws {
        let unmanaged: [String: Any] = [
            "type": "result", "ok": true, "current_mode": "online-local", "supported": false,
            "state_health": "unmanaged-local", "can_adopt_original": true, "can_recover": false,
            "blockers": ["Original backup missing"],
            "preflight": ["adopt-original": ["ok": true, "errors": []]]
        ]
        func check(_ condition: Bool, _ message: String) {
            precondition(condition, message)
        }
        func gate(_ data: [String: Any], hasStatus: Bool = true, busy: Bool = false) -> ControllerActionGate {
            .init(snapshot: data, hasStatus: hasStatus, busy: busy)
        }
        // The script supplies the language through UserDefaults' argument
        // domain, so these checks never change the user's saved preference.
        let english = LanguageSettings.shared.language == .en
        let missingBackup = "Bekannter lokaler Modus erkannt. Verwaltungszustand und vollständige Originalsicherung fehlen. Eine unveränderte Original-App importieren, um Moduswechsel wieder zu ermöglichen."
        check(english ? LT(missingBackup).hasPrefix("A known local mode") : LT(missingBackup) == missingBackup,
              "The missing-backup diagnostic must follow the selected language")
        let examplePath = "/Volumes/Game copies/Original ü.app"
        let dynamicDiagnostic = "Ausgewählte Original-App fehlt: " + examplePath
        check(LT(dynamicDiagnostic) == (english ? "The selected original app is missing: " + examplePath : dynamicDiagnostic),
              "Diagnostic translation must preserve the complete selected path")
        check(gate(unmanaged).canAdoptOriginal, "The known missing-backup blocker must allow explicitly authorized adoption")
        check(!gate(unmanaged, hasStatus: false).canAdoptOriginal, "An unvalidated response cannot enable adoption")
        check(!gate(unmanaged, busy: true).canAdoptOriginal, "Busy operations must prevent adoption")
        for key in ["can_adopt_original", "state_health", "current_mode", "supported"] {
            var value = unmanaged; value.removeValue(forKey: key)
            check(!gate(value).canAdoptOriginal, "Missing \(key) must fail closed")
        }
        for (key, value) in [("can_adopt_original", false as Any), ("state_health", "managed" as Any),
                             ("current_mode", "unknown" as Any), ("current_mode", "online-original" as Any),
                             ("can_recover", true as Any), ("supported", true as Any),
                             ("preflight", ["adopt-original": ["ok": false]] as Any),
                             ("preflight", [:] as [String: Any])] {
            var changed = unmanaged; changed[key] = value
            check(!gate(changed).canAdoptOriginal, "Unsafe \(key) must fail closed")
        }
        check(!gate(unmanaged).canPrepare("online-local"), "Unmanaged mode must not enable preparation")
        check(!gate(unmanaged).canApply("online-local"), "Unmanaged mode must not enable switching")
        check(!gate(unmanaged).canRestore, "Unmanaged mode must not invent an original backup")
        check(ControllerResultPolicy.needsStatusRefreshAfterFailure("adopt-original"), "Adoption requires a fresh status")

        // Foundation may abbreviate /private/var back to the /var symlink.
        // Production profile validation intentionally rejects linked ancestors.
        let canonicalTemporary = realpath(FileManager.default.temporaryDirectory.path, nil)!
        let root = URL(fileURLWithPath: String(cString: canonicalTemporary))
            .appendingPathComponent("sims-ui-regression-\(UUID().uuidString)")
        free(canonicalTemporary)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("runtime"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func writeJSON(_ value: [String: Any], _ name: String) throws {
            try JSONSerialization.data(withJSONObject: value).write(to: root.appendingPathComponent(name))
        }
        try writeJSON(unmanaged, "status.json")
        try writeJSON(["type": "result", "ok": true], "success.json")
        try writeJSON(["type": "result", "ok": false, "error": "Original verification failed"], "failure.json")
        try writeJSON(["type": "result", "ok": true, "current_mode": "online-local", "supported": true,
                       "state_health": "managed", "can_adopt_original": false, "blockers": []], "managed.json")
        let controller = root.appendingPathComponent("runtime/controller")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$7" >> events.log
        case "$7" in
          status)
            if [ -e status-failure ]; then cat failure.json; exit 1; fi
            cat status.json ;;
          adopt-original)
            printf '%s\\n' "$@" > arguments.log
            if [ -e adoption-failure ]; then cat failure.json; exit 1; fi
            cp managed.json status.json
            cat success.json ;;
          prepare|apply)
            printf '%s\\n' "$@" > mode-arguments.log
            cat success.json ;;
          *) cat failure.json; exit 1 ;;
        esac
        """
        try script.write(to: controller, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: controller.path)
        let storage = root.appendingPathComponent("profiles.json")
        let profile = InstallationProfile(id: UUID(), name: "Fixture", accountLabel: "",
                                          appPath: root.appendingPathComponent("Installed.app").path,
                                          packsPath: root.appendingPathComponent("Packs").path,
                                          statePath: root.appendingPathComponent("State").path)
        try InstallationProfiles(selectedID: profile.id, profiles: [profile]).save(to: storage)
        var legacyJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: storage)) as! [String: Any]
        var legacyProfiles = legacyJSON["profiles"] as! [[String: Any]]
        legacyProfiles[0].removeValue(forKey: "localDisplayName")
        legacyJSON["profiles"] = legacyProfiles
        try JSONSerialization.data(withJSONObject: legacyJSON).write(to: storage)
        check(try InstallationProfiles.load(from: storage).selected?.localDisplayName == "Spieler",
              "Legacy profile JSON must default the local display name")
        let initialProfileData = try Data(contentsOf: storage)
        let model = MacModesModel(controllerURL: controller, profileStorageURL: storage)
        var externallyBusy = false
        model.externalOperationIsActive = { externallyBusy }
        var installationNotifications = 0
        model.onInstallationChanged = { _, _ in installationNotifications += 1 }
        @MainActor func waitForIdle() async throws {
            for _ in 0..<1_000 {
                if !model.isBusy { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            preconditionFailure("Fixture controller did not finish")
        }
        func events() throws -> [String] {
            try String(contentsOf: root.appendingPathComponent("events.log"), encoding: .utf8).split(separator: "\n").map(String.init)
        }
        func marker(_ name: String) throws { try Data().write(to: root.appendingPathComponent(name)) }
        model.start()
        try await waitForIdle()
        check(model.hasUnmanagedLocalMode && model.canAdoptOriginal, "Known unmanaged status must be actionable")
        check(model.currentModeID == "online-local", "The recognized mode must remain visible")
        let original = root.appendingPathComponent("Original copy ü.app")
        model.selectOriginalBackup(original)
        check(model.canImportSelectedOriginal, "Choosing an original enables import")
        check(model.selectedProfile == profile, "Choosing a backup must not change the active installation")
        externallyBusy = true
        check(!model.canAdoptOriginal && !model.canImportSelectedOriginal, "External operations must block import")
        model.adoptOriginalBackup()
        check(try events() == ["status"], "A blocked import must not invoke the controller")
        externallyBusy = false
        try marker("adoption-failure")
        model.adoptOriginalBackup()
        check(model.isBusy && !model.canAdoptOriginal, "Import must disable concurrent actions immediately")
        try await waitForIdle()
        check(try events() == ["status", "adopt-original", "status"], "Failed import must refresh status exactly once")
        check(model.operationFailed && model.diagnostic == "Original verification failed", "Refresh must preserve import failure")
        check(model.hasStatus && model.hasUnmanagedLocalMode, "A successful refresh restores trustworthy capabilities")
        let args = try String(contentsOf: root.appendingPathComponent("arguments.log"), encoding: .utf8).split(separator: "\n").map(String.init)
        check(args == profile.controllerArguments + ["adopt-original", "--original-app", original.path, "--json"], "Original path must remain a separate Unicode-safe argument")
        try marker("status-failure")
        model.adoptOriginalBackup()
        try await waitForIdle()
        check(!model.hasStatus && !model.canAdoptOriginal, "A failed refresh must invalidate all adoption capability")
        check(try events() == ["status", "adopt-original", "status", "adopt-original", "status"], "Failed refresh must not retry itself")
        try FileManager.default.removeItem(at: root.appendingPathComponent("status-failure"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("adoption-failure"))
        model.refreshStatus()
        try await waitForIdle()
        model.adoptOriginalBackup()
        try await waitForIdle()
        check(try events() == ["status", "adopt-original", "status", "adopt-original", "status", "status", "adopt-original", "status"], "Successful import must refresh status exactly once")
        check(model.hasStatus && !model.hasUnmanagedLocalMode && !model.canAdoptOriginal, "Successful import refresh must expose managed status")
        check(!model.operationFailed && model.originalBackupURL == nil, "Successful import must clear the selected source")
        let finalProfileData = try Data(contentsOf: storage)
        check(model.selectedProfile == profile && finalProfileData == initialProfileData, "Import must preserve installation profiles")
        check(installationNotifications == 0, "Import does not change installed game files")
        var availableStatus: [String: Any] = [
            "type": "result", "ok": true, "version": "1.130.60.1230",
            "current_mode": "online-original", "supported": true, "blockers": [],
            "can_restore": false, "can_recover": false,
            "prepared_modes": ["online-original", "offline-local"],
            "prepared_display_names": ["offline-local": "Spieler"],
            "modes": ["offline-local": ["available": true, "prepared": true]],
            "preflight": ["prepare": ["ok": true], "apply": ["ok": true], "restore": ["ok": true]]
        ]
        try writeJSON(availableStatus, "status.json")
        model.refreshStatus()
        try await waitForIdle()
        model.selectedMode = .offlineLocal
        model.saveLocalDisplayName(" Alice ")
        try await waitForIdle()
        check(model.localDisplayName == "Alice" && !model.canApply,
              "A changed name must invalidate the old preparation")
        model.prepareSelected()
        try await waitForIdle()
        var modeArguments = try String(contentsOf: root.appendingPathComponent("mode-arguments.log"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        check(Array(modeArguments.suffix(6)) == ["prepare", "--mode", "offline-local", "--display-name", "Alice", "--json"],
              "Prepare must transport the chosen name as a separate argument")
        availableStatus["prepared_display_names"] = ["offline-local": "Alice"]
        try writeJSON(availableStatus, "status.json")
        model.refreshStatus()
        try await waitForIdle()
        check(model.canApply, "Matching prepared name must enable explicit apply")
        model.applySelected()
        try await waitForIdle()
        modeArguments = try String(contentsOf: root.appendingPathComponent("mode-arguments.log"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        check(Array(modeArguments.suffix(6)) == ["apply", "--mode", "offline-local", "--display-name", "Alice", "--json"],
              "Apply must transport the same chosen name")
        let beforeBackupFailure = try events()
        model.beforeMutation = { _ in throw NSError(domain: "fixture-backup", code: 1) }
        model.applySelected()
        try await waitForIdle()
        check(try events() == beforeBackupFailure, "A failed save backup must prevent controller mutation")
        check(model.operationFailed, "Backup failure must remain visible")
        var backupsCompleted = 0
        model.beforeMutation = { _ in backupsCompleted += 1 }
        availableStatus["current_mode"] = "offline-local"
        try writeJSON(availableStatus, "status.json")
        model.refreshStatus()
        try await waitForIdle()
        let beforeRepair = try events().count
        check(model.canRepairCatalogue, "A validated offline installation enables catalogue repair")
        model.repairCatalogue()
        try await waitForIdle()
        check(Array(try events().dropFirst(beforeRepair)) == ["prepare", "status", "apply", "status"],
              "Repair must prepare, revalidate, back up, apply and revalidate without changing modes")
        check(backupsCompleted == 1, "Repair must complete a save backup before applying")
        print("Mac mode adoption UI regression checks passed (\(english ? "EN" : "DE"))")
    }
}

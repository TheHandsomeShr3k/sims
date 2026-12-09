import Foundation

/// Kept independent of UI and Process so malformed responses cannot enable actions.
enum ControllerResultPolicy {
    static func payload(_ result: [String: Any]?) -> [String: Any] {
        var data = result ?? [:]
        if let nested = result?["data"] as? [String: Any] { data.merge(nested) { _, new in new } }
        return data
    }

    static func accepts(_ result: [String: Any]?, exitCode: Int32, malformed: Bool, command: String) -> Bool {
        guard !malformed, exitCode == 0, result?["type"] as? String == "result", result?["ok"] as? Bool == true else { return false }
        if command == "status" || command == "validate" {
            let data = payload(result)
            guard let current = data["current_mode"] as? String, !current.isEmpty,
                  data["supported"] is Bool, data["blockers"] is [Any] else { return false }
        }
        return true
    }

    static func needsStatusRefreshAfterFailure(_ command: String) -> Bool {
        ["prepare", "apply", "restore", "recover", "adopt-original"].contains(command)
    }
}

func macControllerText(_ value: Any?) -> String {
    guard let value, !(value is NSNull) else { return "" }
    if let string = value as? String { return string }
    if let array = value as? [Any] { return array.map(macControllerText).filter { !$0.isEmpty }.joined(separator: "\n") }
    if let object = value as? [String: Any] {
        for key in ["message", "reason", "description", "name", "code"] {
            if let string = object[key] as? String { return string }
        }
        return object.keys.sorted().map { "\($0): \(macControllerText(object[$0]))" }.joined(separator: ", ")
    }
    return String(describing: value)
}

/// Mirrors the established controller gating, including restoration/recovery exceptions.
struct ControllerActionGate {
    var snapshot: [String: Any]
    var hasStatus: Bool
    var busy: Bool

    var supported: Bool { snapshot["supported"] as? Bool == true }
    var blockers: [String] {
        (snapshot["blockers"] as? [Any] ?? []).map(macControllerText).filter { !$0.isEmpty }
    }
    func modeInfo(_ id: String) -> [String: Any] {
        for key in ["modes", "mode_availability", "available_modes", "supported_modes", "supported"] {
            if let object = snapshot[key] as? [String: Any] {
                if let info = object[id] as? [String: Any] { return info }
                if let available = object[id] as? Bool { return ["available": available] }
            }
            if let list = snapshot[key] as? [[String: Any]],
               let info = list.first(where: { macControllerText($0["id"] ?? $0["mode"]) == id }) { return info }
        }
        return [:]
    }
    func available(_ id: String) -> Bool {
        for key in ["available", "supported", "enabled"] {
            if let value = modeInfo(id)[key] as? Bool { return value }
        }
        for key in ["available_modes", "supported_modes", "supported"] {
            if let list = snapshot[key] as? [String] { return list.contains(id) }
        }
        return id != "online-local" && supported
    }
    func prepared(_ id: String) -> Bool {
        if let value = modeInfo(id)["prepared"] as? Bool { return value }
        if let list = snapshot["prepared_modes"] as? [String] { return list.contains(id) }
        if let object = snapshot["prepared_modes"] as? [String: Any] {
            if let value = object[id] as? Bool { return value }
            if let info = object[id] as? [String: Any] { return info["prepared"] as? Bool ?? info["valid"] as? Bool ?? false }
        }
        return false
    }
    func preflightAllows(_ operation: String) -> Bool {
        guard let preflight = snapshot["preflight"] as? [String: Any] else { return true }
        return (preflight[operation] as? [String: Any])?["ok"] as? Bool == true
    }
    func canPrepare(_ id: String) -> Bool {
        hasStatus && !busy && supported && blockers.isEmpty && available(id)
            && preflightAllows(id == "online-original" ? "restore" : "prepare")
    }
    func canApply(_ id: String) -> Bool {
        hasStatus && !busy && supported && blockers.isEmpty && available(id) && prepared(id)
            && preflightAllows(id == "online-original" ? "restore" : "apply")
    }
    var canRestore: Bool {
        let capability = ["can_restore", "restore_available", "restore_supported"]
            .compactMap { snapshot[$0] as? Bool }.first ?? false
        return hasStatus && !busy && blockers.isEmpty && capability && preflightAllows("restore")
    }
    var canRecover: Bool { hasStatus && !busy && snapshot["can_recover"] as? Bool == true }
    var canAdoptOriginal: Bool {
        // The expected missing-backup blocker prevents switching, not importing
        // an independently verified original. Only the backend grants this
        // capability after its process, journal and exact-recipe checks.
        hasStatus && !busy && snapshot["state_health"] as? String == "unmanaged-local"
            && ["offline-local", "online-local"].contains(snapshot["current_mode"] as? String ?? "")
            && snapshot["supported"] as? Bool == false && snapshot["can_recover"] as? Bool != true
            && snapshot["can_adopt_original"] as? Bool == true && preflightAllows("adopt-original")
    }
}

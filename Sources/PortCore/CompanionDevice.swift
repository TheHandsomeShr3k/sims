import Foundation

public struct CompanionDevice: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let kind: String
    public let connected: Bool
}
public struct SaveTransfer: Codable, Sendable {
    public let schema: Int
    public let id: String
    public let expected: [SaveRecord]
    public let incoming: [SaveRecord]
    public init(expected: [SaveRecord], incoming: [SaveRecord]) {
        schema = 1; id = UUID().uuidString; self.expected = expected; self.incoming = incoming
    }
}
public struct DeviceReceipt: Codable, Sendable {
    public let runtime: String
    public let date: Double
    public let freeBytes: Int64
    public let transferID: String?
    public let transferDate: Double?
    public let outcome: String?
}
/// No shell interpolation. devicectl enforces a bounded command timeout; output
/// goes to files to avoid pipe deadlocks during large save transfers.
public struct CompanionDeviceClient: Sendable {
    public static let bundleID = "com.ea.sims4.ipadport"
    public static let savesPath = "Documents/Electronic Arts/The Sims 4/saves"
    public init() {}
    public func command(_ arguments: [String]) async throws -> Data {
        try Task.checkCancellation()
        let data = try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let folder = fm.temporaryDirectory.appendingPathComponent("sims-device-" + UUID().uuidString)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: folder) }
            let output = folder.appendingPathComponent("result.json"), log = folder.appendingPathComponent("log.txt")
            fm.createFile(atPath: log.path, contents: nil)
            let handle = try FileHandle(forWritingTo: log); defer { try? handle.close() }
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["devicectl"] + arguments + ["--timeout", "120", "--json-output", output.path]
            process.standardOutput = handle; process.standardError = handle
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = (try? String(contentsOf: log, encoding: .utf8)) ?? "devicectl failed"
                throw PortError.invalid(String(message.suffix(3000)))
            }
            return try Data(contentsOf: output)
        }.value
        try Task.checkCancellation()
        return data
    }
    public static func result(_ data: Data) throws -> [String: Any] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["info"] as? [String: Any])?["outcome"] as? String == "success",
              let result = root["result"] as? [String: Any] else { throw PortError.invalid("Ungültige Geräteantwort.") }
        return result
    }
    public func devices() async throws -> [CompanionDevice] {
        let data = try await command(["list", "devices"])
        return try Self.parseDevices(data)
    }
    public static func parseDevices(_ data: Data) throws -> [CompanionDevice] {
        guard let devices = try result(data)["devices"] as? [[String: Any]] else { throw PortError.invalid("Geräteliste fehlt.") }
        return devices.compactMap { d in
            let props = d["properties"] as? [String: [String: Any]] ?? [:]
            let hw = props["hardware"] ?? d["hardwareProperties"] as? [String: Any] ?? [:]
            let state = props["state"] ?? d["deviceProperties"] as? [String: Any] ?? [:]
            let connection = props["connection"] ?? d["connectionProperties"] as? [String: Any] ?? [:]
            guard hw["reality"] as? String != "simulated", let id = d["identifier"] as? String,
                  let kind = hw["deviceType"] as? String, ["iPhone", "iPad"].contains(kind) else { return nil }
            return CompanionDevice(id: id, name: state["name"] as? String ?? kind, kind: kind,
                                   connected: ["connected", "available"].contains(connection["state"] as? String ?? connection["tunnelState"] as? String ?? ""))
        }.sorted { $0.connected && !$1.connected || ($0.connected == $1.connected && $0.name < $1.name) }
    }
    public func runtime(device: String) async throws -> String? {
        let data = try await command(["device", "info", "apps", "--device", device])
        guard let apps = try Self.result(data)["apps"] as? [[String: Any]] else { throw PortError.invalid("App-Liste fehlt.") }
        return apps.first { $0["bundleIdentifier"] as? String == Self.bundleID }?["version"] as? String
    }
    public func requireStopped(device: String) async throws {
        let data = try await command(["device", "info", "processes", "--device", device])
        let result = try Self.result(data)
        guard let processes = result["runningProcesses"] as? [[String: Any]] else { throw PortError.invalid("Prozessstatus konnte nicht geprüft werden.") }
        if processes.contains(where: { String(describing: $0).contains("TheSims4.app/") }) {
            throw PortError.invalid("Bitte Die Sims 4 auf dem Gerät schließen und erneut versuchen.")
        }
    }
    public func copy(device: String, from source: String, to destination: String, upload: Bool) async throws {
        _ = try await command(["device", "copy", upload ? "to" : "from", "--device", device,
                               "--domain-type", "appDataContainer", "--domain-identifier", Self.bundleID,
                               "--source", source, "--destination", destination])
    }
    public func files(device: String, path: String) async throws -> [[String: Any]] {
        let data = try await command(["device", "info", "files", "--device", device,
                                     "--domain-type", "appDataContainer", "--domain-identifier", Self.bundleID,
                                     "--subdirectory", path])
        guard let files = try Self.result(data)["files"] as? [[String: Any]] else { throw PortError.invalid("Dateiliste fehlt.") }
        return files
    }
    public func downloadSaves(device: String, to target: URL) async throws -> [SaveRecord] {
        try await requireStopped(device: device)
        let list = try await files(device: device, path: Self.savesPath)
        try SaveLibrary.safeDirectory(target, create: true)
        if !list.isEmpty { try await copy(device: device, from: Self.savesPath, to: target.path, upload: false) }
        return try SaveLibrary.inventory(target)
    }
    public func stageTransfer(device: String, source: URL, transfer: SaveTransfer, workspace: URL) async throws {
        try await requireStopped(device: device)
        let existing = try await files(device: device, path: "Documents")
        if existing.contains(where: { String(describing: $0).contains("BobaTransfers/ready.json") }) {
            throw PortError.invalid("Eine Übertragung wartet noch auf den nächsten Spielstart. Bitte zuerst übernehmen und danach neu vergleichen.")
        }
        let incoming = workspace.appendingPathComponent("incoming")
        try SaveLibrary.copy(transfer.incoming, from: source, to: incoming)
        let payload = "Documents/BobaTransfers/" + transfer.id + "/saves"
        try await copy(device: device, from: incoming.path, to: payload, upload: true)
        // Verify bytes received before publishing the ready manifest.
        let check = workspace.appendingPathComponent("readback")
        try await copy(device: device, from: payload, to: check.path, upload: false)
        guard SaveLibrary.sameContent(transfer.incoming, try SaveLibrary.inventory(check)) else { throw PortError.invalid("Geräteübertragung nicht vollständig. Die Spielstände bleiben unverändert.") }
        try await requireStopped(device: device)
        let manifest = workspace.appendingPathComponent("ready.json")
        try JSONEncoder().encode(transfer).write(to: manifest, options: .atomic)
        try await copy(device: device, from: manifest.path, to: "Documents/BobaTransfers/ready.json", upload: true)
    }
}

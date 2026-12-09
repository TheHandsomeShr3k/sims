import Foundation

struct MacControllerExecution: Sendable {
    var finalData: Data?
    var exitCode: Int32
    var malformed: Bool
    var diagnostic: String
}

private final class ControllerErrorBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ incoming: Data) {
        lock.lock(); defer { lock.unlock() }
        if data.count < 16_384 { data.append(incoming.prefix(16_384 - data.count)) }
    }
    func text() -> String {
        lock.lock(); defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

/// No shell interpolation, no automatic apply, and one bounded JSON result per process.
enum MacModesControllerClient {
    static func execute(controller: URL, profile: InstallationProfile, arguments: [String],
                        onProgress: @escaping @Sendable (Data) -> Void) async -> MacControllerExecution {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = controller
            process.arguments = profile.controllerArguments + arguments + ["--json"]
            process.currentDirectoryURL = controller.deletingLastPathComponent().deletingLastPathComponent()
            var environment = ProcessInfo.processInfo.environment
            environment["PYTHONDONTWRITEBYTECODE"] = "1"
            environment["PYTHONUNBUFFERED"] = "1"
            environment.removeValue(forKey: "PYTHONPATH")
            environment.removeValue(forKey: "PYTHONHOME")
            process.environment = environment
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            let errorBuffer = ControllerErrorBuffer()
            errors.fileHandleForReading.readabilityHandler = { handle in
                errorBuffer.append(handle.availableData)
            }
            var final: Data?
            var malformed = false
            var buffer = Data()
            var discardingOversizeLine = false
            func consume(_ line: Data) {
                guard !line.isEmpty else { return }
                guard line.count <= 4_194_304,
                      let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                    malformed = true; return
                }
                switch event["type"] as? String {
                case "result":
                    if final != nil { malformed = true }
                    final = line
                case "progress":
                    guard final == nil else { malformed = true; return }
                    onProgress(line)
                default: malformed = true
                }
            }
            do {
                try process.run()
                while true {
                    let chunk = output.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    while let newline = buffer.firstIndex(of: 10) {
                        if !discardingOversizeLine { consume(Data(buffer[..<newline])) }
                        discardingOversizeLine = false
                        buffer.removeSubrange(...newline)
                    }
                    if buffer.count > 4_194_304 {
                        malformed = true
                        discardingOversizeLine = true
                        buffer.removeAll(keepingCapacity: false)
                    }
                }
                if !buffer.isEmpty && !discardingOversizeLine { consume(buffer) }
                process.waitUntilExit()
                errors.fileHandleForReading.readabilityHandler = nil
                errorBuffer.append(errors.fileHandleForReading.readDataToEndOfFile())
                return .init(finalData: final, exitCode: process.terminationStatus,
                             malformed: malformed, diagnostic: errorBuffer.text())
            } catch {
                errors.fileHandleForReading.readabilityHandler = nil
                return .init(finalData: nil, exitCode: -1, malformed: false, diagnostic: error.localizedDescription)
            }
        }.value
    }
}

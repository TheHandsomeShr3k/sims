import Foundation
import AppKit
import Darwin
import PortCore

@main
struct SimsUpdateInstallerMain {
    static func main() async {
        var planURL: URL?
        var installedBuild: Int?
        do {
            let arguments = CommandLine.arguments
            guard arguments.count == 5, arguments[1] == "--plan", arguments[3] == "--parent-pid",
                  let parent = Int32(arguments[4]) else { throw GitHubUpdateInstallerError.invalidPlan }
            let input = URL(fileURLWithPath: arguments[2]).standardizedFileURL
            let plan = try GitHubUpdateInstaller.readPlan(at: input)
            // This helper can only replace the app bundle that supplied it.
            guard let runningHelper = Bundle.main.executableURL,
                  runningHelper.resolvingSymlinksInPath().standardizedFileURL == plan.targetApp.appending(path: "Contents/MacOS/SimsUpdateInstaller").standardizedFileURL else { throw GitHubUpdateInstallerError.invalidPlan }
            planURL = input
            try await GitHubUpdateInstaller.waitForParentExit(parent)
            let anotherInstance = await MainActor.run {
                NSRunningApplication.runningApplications(withBundleIdentifier: plan.staged.manifest.bundleIdentifier).contains {
                    $0.processIdentifier != getpid() && $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == plan.targetApp.standardizedFileURL
                }
            }
            guard !anotherInstance else { throw GitHubUpdateInstallerError.busy }
            _ = try await GitHubUpdateInstaller.install(plan: plan, relaunch: false)
            installedBuild = plan.staged.manifest.build
            // Commit the outcome before the new app reads it on launch.
            try? GitHubUpdateInstaller.writeResult(at: input, status: "installed", build: installedBuild)
            let launch = Process(); launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            launch.arguments = ["-n", plan.targetApp.path]
            launch.standardOutput = FileHandle.nullDevice; launch.standardError = FileHandle.nullDevice
            do { try launch.run(); launch.waitUntilExit(); guard launch.terminationStatus == 0 else { throw GitHubUpdateInstallerError.relaunchFailed } }
            catch { throw GitHubUpdateInstallerError.relaunchFailed }
            exit(EXIT_SUCCESS)
        } catch {
            if let planURL { try? GitHubUpdateInstaller.writeResult(at: planURL, status: installedBuild == nil ? errorCode(error) : "installed-relaunch-required", build: installedBuild) }
            // Fixed codes only. No account data, URLs, paths or arbitrary error text.
            FileHandle.standardError.write(Data(("sims-update: " + errorCode(error) + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }
    private static func errorCode(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        switch error {
        case GitHubUpdateInstallerError.parentTimeout: return "parent-still-running"
        case GitHubUpdateInstallerError.changedTarget: return "target-changed"
        case GitHubUpdateInstallerError.busy: return "busy"
        case GitHubUpdateInstallerError.rollbackFailed: return "rollback-required"
        case GitHubUpdateInstallerError.relaunchFailed: return "installed-relaunch-required"
        case GitHubUpdateError.targetNotWritable: return "target-not-writable"
        case GitHubUpdateError.signature: return "signature-invalid"
        case GitHubUpdateError.integrity: return "integrity-failed"
        default: return "not-installed"
        }
    }
}

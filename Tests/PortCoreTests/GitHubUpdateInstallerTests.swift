import Foundation
import Darwin
import Testing
@testable import PortCore

@Suite("Whole-app update installer: owned fixtures only")
struct GitHubUpdateInstallerTests {
    struct Fixture {
        let root: URL
        let source: URL
        let target: URL
        init() throws {
            let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            root = base.appending(path: "sims-install-test-\(UUID().uuidString)")
            source = root.appending(path: "source.app")
            target = root.appending(path: "Sims.app")
            for app in [source, target] { try FileManager.default.createDirectory(at: app.appending(path: "Contents"), withIntermediateDirectories: true) }
            try Data("new app".utf8).write(to: source.appending(path: "Contents/data"))
            try Data("old app".utf8).write(to: target.appending(path: "Contents/data"))
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        func snapshots() throws -> ([GitHubUpdateFile], [GitHubUpdateFile]) {
            (try GitHubUpdateVerifier.inventory(source), try GitHubUpdateVerifier.inventory(target))
        }
    }
    private static let required = ["Contents/Info.plist", "Contents/MacOS/sims", "Contents/MacOS/SimsUpdateInstaller", "Contents/Resources/MacModes/controller/sims4_modes", "Contents/Resources/MacModes/profiles/test.json", "Contents/Resources/Sims4/profile.json", "Contents/Resources/Sims4/runtime.zip", "Contents/Resources/Sims4/SimsPackManifest.json"]
    private func localPlan(in root: URL) throws -> GitHubInstallPlan {
        let fm = FileManager.default, stage = root.appending(path: "release-\(UUID().uuidString)")
        let app = stage.appending(path: "unpacked/Sims.app")
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stage.path)
        try Data("staged".utf8).write(to: app.appending(path: "file"))
        let archive = stage.appending(path: "update.zip")
        try Data("archive fixture".utf8).write(to: archive)
        let manifest = GitHubUpdateManifest(schema: 1, version: "2.0", build: 2, bundleIdentifier: "dev.porttoios.mac", minimumMacOS: "14.0", architecture: "arm64", asset: "Sims.zip", sha256: try GitHubUpdateVerifier.hashFile(archive).sha256,
            components: ["app": "2.0", "runtime": "1.33", "profiles": "1", "tools": "1", "fixes": "1"], requiredFiles: Self.required)
        let staged = GitHubStagedUpdate(directory: stage, appURL: app, archiveURL: archive, manifest: manifest, files: try GitHubUpdateVerifier.inventory(app))
        return GitHubInstallPlan(staged: staged, targetApp: root.appending(path: "Sims.app"), currentBuild: 1)
    }
    private func writePlan(_ plan: GitHubInstallPlan) throws -> URL {
        let path = plan.staged.directory.appending(path: "install-plan.json")
        try JSONEncoder().encode(plan).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        return path
    }

    @Test("Atomic replacement preserves the previous app and unrelated files")
    func replacementAndBackup() async throws {
        let f = try Fixture(); defer { f.remove() }; let (source, old) = try f.snapshots()
        let unrelated = f.root.appending(path: "keep.txt"); try Data("user file".utf8).write(to: unrelated)
        let receipt = try await GitHubUpdateInstaller.transact(source: f.source, target: f.target, expectedSource: source, expectedTarget: old, previousBuild: 1, installedBuild: 2) { _ in }
        #expect(try GitHubUpdateVerifier.inventory(f.target) == source)
        #expect(try GitHubUpdateVerifier.inventory(receipt.backupApp) == old)
        #expect(try GitHubUpdateVerifier.inventory(f.source) == source)
        #expect(try String(contentsOf: unrelated, encoding: .utf8) == "user file")
        #expect(receipt.previousBuild == 1 && receipt.installedBuild == 2)
    }

    @Test("Changed destination after planning is preserved and rejected")
    func changedTarget() async throws {
        let f = try Fixture(); defer { f.remove() }; let (source, old) = try f.snapshots()
        try Data("user changed app".utf8).write(to: f.target.appending(path: "Contents/data"))
        await #expect(throws: GitHubUpdateInstallerError.changedTarget) {
            try await GitHubUpdateInstaller.transact(source: f.source, target: f.target, expectedSource: source, expectedTarget: old, previousBuild: 1, installedBuild: 2) { _ in }
        }
        #expect(try String(contentsOf: f.target.appending(path: "Contents/data"), encoding: .utf8) == "user changed app")
    }

    @Test("Changed staged bytes cannot replace the installed app")
    func changedSource() async throws {
        let f = try Fixture(); defer { f.remove() }; let (source, old) = try f.snapshots()
        try Data("tampered".utf8).write(to: f.source.appending(path: "Contents/data"))
        await #expect(throws: GitHubUpdateError.integrity) {
            try await GitHubUpdateInstaller.transact(source: f.source, target: f.target, expectedSource: source, expectedTarget: old, previousBuild: 1, installedBuild: 2) { _ in }
        }
        #expect(try GitHubUpdateVerifier.inventory(f.target) == old)
    }

    @Test("A failed pre-install validation leaves the current app intact")
    func preflightFailure() async throws {
        let f = try Fixture(); defer { f.remove() }; let (source, old) = try f.snapshots()
        await #expect(throws: GitHubUpdateError.signature) {
            try await GitHubUpdateInstaller.transact(source: f.source, target: f.target, expectedSource: source, expectedTarget: old, previousBuild: 1, installedBuild: 2) { _ in throw GitHubUpdateError.signature }
        }
        #expect(try GitHubUpdateVerifier.inventory(f.target) == old)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path).filter { $0.hasPrefix(".SimsUpdateBackup-") }.isEmpty)
    }

    @Test("Post-exchange validation failure atomically restores the old app")
    func rollback() async throws {
        let f = try Fixture(); defer { f.remove() }; let (source, old) = try f.snapshots()
        await #expect(throws: GitHubUpdateError.signature) {
            try await GitHubUpdateInstaller.transact(source: f.source, target: f.target, expectedSource: source, expectedTarget: old, previousBuild: 1, installedBuild: 2) { candidate in
                if candidate == f.target { throw GitHubUpdateError.signature }
            }
        }
        #expect(try GitHubUpdateVerifier.inventory(f.target) == old)
        #expect(try GitHubUpdateVerifier.inventory(f.source) == source)
    }

    @Test("Cancellation after exchange still completes rollback")
    func cancellationRollback() async throws {
        let f = try Fixture(); defer { f.remove() }; let (source, old) = try f.snapshots()
        let operation = Task {
            try await GitHubUpdateInstaller.transact(source: f.source, target: f.target, expectedSource: source, expectedTarget: old, previousBuild: 1, installedBuild: 2) { candidate in
                if candidate == f.target { withUnsafeCurrentTask { $0?.cancel() }; try Task.checkCancellation() }
            }
        }
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(try GitHubUpdateVerifier.inventory(f.target) == old)
    }

    @Test("Target symlinks are refused without changing their destinations")
    func targetSymlink() async throws {
        let f = try Fixture(); defer { f.remove() }; let (source, old) = try f.snapshots()
        let alias = f.root.appending(path: "Alias.app")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.target)
        await #expect(throws: GitHubUpdateInstallerError.changedTarget) {
            try await GitHubUpdateInstaller.transact(source: f.source, target: alias, expectedSource: source, expectedTarget: old, previousBuild: 1, installedBuild: 2) { _ in }
        }
        #expect(try GitHubUpdateVerifier.inventory(f.target) == old)
    }

    @Test("Plan is private, bounded, and bound to its own release directory")
    func planPermissionsAndLocation() throws {
        let f = try Fixture(); defer { f.remove() }; let plan = try localPlan(in: f.root), path = try writePlan(plan)
        #expect(try GitHubUpdateInstaller.readPlan(at: path).staged.manifest.build == 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.path)
        #expect(throws: GitHubUpdateInstallerError.invalidPlan) { try GitHubUpdateInstaller.readPlan(at: path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        let other = f.root.appending(path: "install-plan.json")
        try FileManager.default.copyItem(at: path, to: other)
        #expect(throws: GitHubUpdateInstallerError.invalidPlan) { try GitHubUpdateInstaller.readPlan(at: other) }
        #expect(throws: GitHubUpdateInstallerError.invalidPlan) { try GitHubUpdateInstaller.validatePlanShape(plan, now: plan.createdAt.addingTimeInterval(8 * 86400)) }
    }

    @Test("Plan symlinks and hard links are rejected")
    func planLinks() throws {
        let f = try Fixture(); defer { f.remove() }; let plan = try localPlan(in: f.root), path = try writePlan(plan)
        let moved = plan.staged.directory.appending(path: "original.json")
        try FileManager.default.moveItem(at: path, to: moved)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: moved)
        #expect(throws: GitHubUpdateInstallerError.invalidPlan) { try GitHubUpdateInstaller.readPlan(at: path) }
        try FileManager.default.removeItem(at: path)
        #expect(link(moved.path, path.path) == 0)
        #expect(throws: GitHubUpdateInstallerError.invalidPlan) { try GitHubUpdateInstaller.readPlan(at: path) }
    }

    @Test("Result is atomic and private, and never overwrites an unrelated link")
    func resultGuard() throws {
        let f = try Fixture(); defer { f.remove() }; let plan = try localPlan(in: f.root), path = try writePlan(plan)
        let result = plan.staged.directory.appending(path: "result.json")
        try GitHubUpdateInstaller.writeResult(at: path, status: "not-installed")
        try GitHubUpdateInstaller.writeResult(at: path, status: "installed", build: 2)
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: result)) as? [String: Any])
        #expect(object["status"] as? String == "installed")
        #expect(object["build"] as? Int == 2)
        #expect((try FileManager.default.attributesOfItem(atPath: result.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let other = f.root.appending(path: "unrelated.json")
        try Data("preserve".utf8).write(to: other)
        try FileManager.default.removeItem(at: result)
        try FileManager.default.createSymbolicLink(at: result, withDestinationURL: other)
        #expect(throws: GitHubUpdateInstallerError.invalidPlan) { try GitHubUpdateInstaller.writeResult(at: path, status: "installed", build: 2) }
        #expect(try String(contentsOf: other, encoding: .utf8) == "preserve")
    }

    @Test("Restart preparation atomically replaces its private plan and clears only its result")
    func prepareRestart() throws {
        let f = try Fixture(); defer { f.remove() }; let plan = try localPlan(in: f.root)
        let path = try GitHubUpdateInstaller.preparePlan(plan)
        try GitHubUpdateInstaller.writeResult(at: path, status: "not-installed")
        _ = try GitHubUpdateInstaller.preparePlan(plan)
        #expect(!FileManager.default.fileExists(atPath: plan.staged.directory.appending(path: "result.json").path))
        #expect(try GitHubUpdateInstaller.readPlan(at: path).currentBuild == 1)
        #expect((try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("Preparation refuses a redirected staging directory before deleting or writing")
    func prepareSymlinkAncestor() throws {
        let f = try Fixture(); defer { f.remove() }; let plan = try localPlan(in: f.root)
        let moved = f.root.appending(path: "outside-staging")
        try FileManager.default.moveItem(at: plan.staged.directory, to: moved)
        let preserved = moved.appending(path: "result.json")
        try Data("preserve unrelated result".utf8).write(to: preserved)
        try FileManager.default.createSymbolicLink(at: plan.staged.directory, withDestinationURL: moved)
        #expect(throws: GitHubUpdateInstallerError.invalidPlan) { try GitHubUpdateInstaller.preparePlan(plan) }
        #expect(try String(contentsOf: preserved, encoding: .utf8) == "preserve unrelated result")
        #expect(!FileManager.default.fileExists(atPath: moved.appending(path: "install-plan.json").path))
    }

    @Test("Tampered archive is rejected before bundle execution or replacement")
    func archiveIntegrity() async throws {
        let f = try Fixture(); defer { f.remove() }; let plan = try localPlan(in: f.root), old = try GitHubUpdateVerifier.inventory(f.target)
        try Data("changed archive".utf8).write(to: plan.staged.archiveURL)
        await #expect(throws: GitHubUpdateError.integrity) { try await GitHubUpdateInstaller.install(plan: plan, relaunch: false) }
        #expect(try GitHubUpdateVerifier.inventory(f.target) == old)
    }

    @Test("Wait guard never proceeds while its parent is running")
    func parentWait() async throws {
        let child = Process(); child.executableURL = URL(fileURLWithPath: "/bin/sleep"); child.arguments = ["2"]
        try child.run(); defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        await #expect(throws: GitHubUpdateInstallerError.parentTimeout) { try await GitHubUpdateInstaller.waitForParentExit(child.processIdentifier, timeout: 0) }
        child.terminate(); child.waitUntilExit()
        try await GitHubUpdateInstaller.waitForParentExit(child.processIdentifier, timeout: 0.1)
        await #expect(throws: GitHubUpdateInstallerError.invalidParent) { try await GitHubUpdateInstaller.waitForParentExit(getpid(), timeout: 0) }
    }

    @Test("Internal framework links survive a verified whole-app transaction")
    func containedFrameworkLink() async throws {
        let f = try Fixture(); defer { f.remove() }
        let framework = f.source.appending(path: "Contents/Python.framework")
        try FileManager.default.createDirectory(at: framework.appending(path: "Versions/A/Resources"), withIntermediateDirectories: true)
        try Data("python resource".utf8).write(to: framework.appending(path: "Versions/A/Resources/data"))
        try FileManager.default.createSymbolicLink(atPath: framework.appending(path: "Versions/Current").path, withDestinationPath: "A")
        try FileManager.default.createSymbolicLink(atPath: framework.appending(path: "Resources").path, withDestinationPath: "Versions/Current/Resources")
        let (source, old) = try f.snapshots()
        _ = try await GitHubUpdateInstaller.transact(source: f.source, target: f.target, expectedSource: source, expectedTarget: old, previousBuild: 1, installedBuild: 2) { _ in }
        #expect(try GitHubUpdateVerifier.inventory(f.target) == source)
        #expect(try String(contentsOf: f.target.appending(path: "Contents/Python.framework/Resources/data"), encoding: .utf8) == "python resource")
    }

    @Test("Real signed arm64 fixture replaces the complete app without launching it")
    func signedFixtureInstall() async throws {
        let f = try Fixture(); defer { f.remove() }
        let basePlan = try localPlan(in: f.root), fm = FileManager.default
        let cSource = f.root.appending(path: "fixture.c")
        try Data("int main(void) { return 0; }\n".utf8).write(to: cSource)
        let binary = f.root.appending(path: "fixture-bin")
        _ = try await command("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-target", "arm64-apple-macos14.0", cSource.path, "-o", binary.path])
        for (app, version, build) in [(f.target, "1.0", 1), (basePlan.staged.appURL, "2.0", 2)] {
            try fm.removeItem(at: app)
            for path in Self.required {
                let destination = app.appending(path: path)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if path == "Contents/MacOS/sims" || path == "Contents/MacOS/SimsUpdateInstaller" || path == "Contents/Resources/MacModes/controller/sims4_modes" {
                    try fm.copyItem(at: binary, to: destination)
                } else { try Data("{\"fixtureBuild\":\(build)}".utf8).write(to: destination) }
            }
            let info: [String: Any] = ["CFBundleIdentifier": "dev.porttoios.mac", "CFBundleName": "SimsFixture", "CFBundleExecutable": "sims", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version, "CFBundleVersion": String(build), "LSMinimumSystemVersion": "14.0"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appending(path: "Contents/Info.plist"))
            _ = try await command("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", app.path])
        }
        // A genuine ZIP is rebound to the staged manifest, then both copies are
        // revalidated by the production install path (including codesign).
        try fm.removeItem(at: basePlan.staged.archiveURL)
        _ = try await command("/usr/bin/ditto", ["-c", "-k", "--keepParent", basePlan.staged.appURL.path, basePlan.staged.archiveURL.path])
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(basePlan.staged.manifest)) as? [String: Any])
        object["sha256"] = try GitHubUpdateVerifier.hashFile(basePlan.staged.archiveURL).sha256
        let manifest = try JSONDecoder().decode(GitHubUpdateManifest.self, from: JSONSerialization.data(withJSONObject: object))
        let sourceInventory = try GitHubUpdateVerifier.inventory(basePlan.staged.appURL), oldInventory = try GitHubUpdateVerifier.inventory(f.target)
        let staged = GitHubStagedUpdate(directory: basePlan.staged.directory, appURL: basePlan.staged.appURL, archiveURL: basePlan.staged.archiveURL, manifest: manifest, files: sourceInventory)
        let plan = GitHubInstallPlan(staged: staged, targetApp: f.target, currentBuild: 1)
        let receipt = try await GitHubUpdateInstaller.install(plan: plan, relaunch: false)
        #expect(try GitHubUpdateVerifier.inventory(f.target) == sourceInventory)
        #expect(try GitHubUpdateVerifier.inventory(receipt.backupApp) == oldInventory)
        try await GitHubUpdateVerifier.verifyBundle(f.target, manifest: manifest)
        await #expect(throws: GitHubUpdateInstallerError.changedTarget) { try await GitHubUpdateInstaller.install(plan: plan, relaunch: false) }
    }
}

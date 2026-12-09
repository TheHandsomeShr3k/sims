import Foundation
import Darwin

public enum GitHubUpdateInstallerError: Error, Sendable, Equatable {
    case invalidPlan, invalidParent, parentTimeout, changedTarget, busy, replacementFailed, rollbackFailed, relaunchFailed
}
public struct GitHubInstallReceipt: Sendable {
    public let targetApp: URL
    public let backupApp: URL
    public let previousBuild: Int
    public let installedBuild: Int
}

/// Whole-app replacement only, without elevation, downloaded scripts or network.
public enum GitHubUpdateInstaller {
    /// Prepare a restart request only inside the private, real staging tree.
    /// The app calls this before launching the helper; no user-controlled path
    /// is unlinked or written through a symbolic-link ancestor.
    public static func preparePlan(_ plan: GitHubInstallPlan) throws -> URL {
        try validatePlanShape(plan)
        let stage = try openDirectory(plan.staged.directory); defer { close(stage) }
        var stageStat = stat()
        guard fstat(stage, &stageStat) == 0, stageStat.st_uid == getuid(), stageStat.st_mode & 0o077 == 0 else { throw GitHubUpdateInstallerError.invalidPlan }
        let app = try openDirectory(plan.staged.appURL); defer { close(app) }
        let target = try openDirectory(plan.targetApp); defer { close(target) }
        func priorRecord(_ name: String, maximum: Int64) throws -> stat? {
            var value = stat()
            if fstatat(stage, name, &value, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw GitHubUpdateError.storage }; return nil
            }
            guard value.st_mode & S_IFMT == S_IFREG, value.st_uid == getuid(), value.st_nlink == 1,
                  value.st_mode & 0o077 == 0, value.st_size > 0, value.st_size <= maximum else { throw GitHubUpdateInstallerError.invalidPlan }
            return value
        }
        let priorPlan = try priorRecord("install-plan.json", maximum: 16_777_216)
        let priorResult = try priorRecord("result.json", maximum: 16_384)
        let bytes = try JSONEncoder().encode(plan)
        guard bytes.count <= 16_777_216 else { throw GitHubUpdateInstallerError.invalidPlan }
        let temporary = ".plan-\(UUID().uuidString).tmp"
        let output = openat(stage, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw GitHubUpdateError.storage }
        defer { close(output); _ = unlinkat(stage, temporary, 0) }
        let complete = bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }; var sent = 0
            while sent < raw.count {
                let count = write(output, base.advanced(by: sent), raw.count - sent)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { return false }; sent += count
            }
            return true
        }
        func stillMatches(_ previous: stat?, name: String) -> Bool {
            var current = stat()
            if fstatat(stage, name, &current, AT_SYMLINK_NOFOLLOW) != 0 { return previous == nil && errno == ENOENT }
            guard let previous else { return false }; return sameFile(previous, current)
        }
        guard complete, fsync(output) == 0,
              stillMatches(priorPlan, name: "install-plan.json"), stillMatches(priorResult, name: "result.json"),
              renameat(stage, temporary, stage, "install-plan.json") == 0 else { throw GitHubUpdateError.storage }
        if priorResult != nil {
            guard stillMatches(priorResult, name: "result.json"), unlinkat(stage, "result.json", 0) == 0 else { throw GitHubUpdateError.storage }
        }
        guard fsync(stage) == 0 else { throw GitHubUpdateError.storage }
        let url = plan.staged.directory.appending(path: "install-plan.json")
        _ = try readPlan(at: url)
        return url
    }

    public static func readPlan(at url: URL) throws -> GitHubInstallPlan {
        let parent = try openDirectory(url.deletingLastPathComponent()); defer { close(parent) }
        guard url.lastPathComponent == "install-plan.json" else { throw GitHubUpdateInstallerError.invalidPlan }
        let fd = openat(parent, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw GitHubUpdateInstallerError.invalidPlan }; defer { close(fd) }
        var before = stat(), after = stat(), named = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == getuid(), before.st_nlink == 1, before.st_mode & 0o077 == 0,
              before.st_size > 0, before.st_size <= 16_777_216 else { throw GitHubUpdateInstallerError.invalidPlan }
        var bytes = Data(count: Int(before.st_size))
        let complete = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }; var got = 0
            while got < raw.count {
                let amount = read(fd, base.advanced(by: got), raw.count - got)
                if amount < 0 && errno == EINTR { continue }; if amount <= 0 { return false }; got += amount
            }
            return true
        }
        guard complete, fstat(fd, &after) == 0, sameFile(before, after),
              fstatat(parent, url.lastPathComponent, &named, AT_SYMLINK_NOFOLLOW) == 0, sameFile(after, named),
              let plan = try? JSONDecoder().decode(GitHubInstallPlan.self, from: bytes),
              plan.staged.directory.standardizedFileURL.path == url.deletingLastPathComponent().standardizedFileURL.path else { throw GitHubUpdateInstallerError.invalidPlan }
        try validatePlanShape(plan); return plan
    }

    public static func waitForParentExit(_ pid: Int32, timeout: TimeInterval = 300) async throws {
        guard pid > 1, pid != getpid(), timeout >= 0, timeout <= 600 else { throw GitHubUpdateInstallerError.invalidParent }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(timeout * 1000)))
        while true {
            try Task.checkCancellation()
            if kill(pid, 0) != 0 {
                if errno == ESRCH { return }; if errno != EPERM { throw GitHubUpdateInstallerError.invalidParent }
            }
            guard ContinuousClock.now < deadline else { throw GitHubUpdateInstallerError.parentTimeout }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Atomic, private status only. A stale owned result may be replaced; an
    /// unexpected link or other user's file is never followed or overwritten.
    public static func writeResult(at planURL: URL, status: String, build: Int? = nil) throws {
        let allowed: Set<String> = ["installed", "installed-relaunch-required", "cancelled", "parent-still-running", "target-changed", "busy", "rollback-required", "target-not-writable", "signature-invalid", "integrity-failed", "not-installed"]
        guard allowed.contains(status), build.map({ $0 > 0 }) ?? true else { throw GitHubUpdateInstallerError.invalidPlan }
        _ = try readPlan(at: planURL)
        let directory = try openDirectory(planURL.deletingLastPathComponent()); defer { close(directory) }
        var attributes = stat(), existing = stat()
        guard fstat(directory, &attributes) == 0, attributes.st_uid == getuid(), attributes.st_mode & 0o077 == 0 else { throw GitHubUpdateInstallerError.invalidPlan }
        let hadResult = fstatat(directory, "result.json", &existing, AT_SYMLINK_NOFOLLOW) == 0
        guard hadResult || errno == ENOENT else { throw GitHubUpdateError.storage }
        if hadResult {
            guard existing.st_mode & S_IFMT == S_IFREG, existing.st_uid == getuid(), existing.st_nlink == 1,
                  existing.st_mode & 0o077 == 0, existing.st_size <= 16_384 else { throw GitHubUpdateInstallerError.invalidPlan }
        }
        var value: [String: Any] = ["schema": 1, "status": status]
        if let build { value["build"] = build }
        let bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        let name = ".result-\(UUID().uuidString).tmp"
        let output = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw GitHubUpdateError.storage }
        defer { close(output); _ = unlinkat(directory, name, 0) }
        let complete = bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }; var sent = 0
            while sent < raw.count {
                let amount = write(output, base.advanced(by: sent), raw.count - sent)
                if amount < 0 && errno == EINTR { continue }
                if amount <= 0 { return false }; sent += amount
            }
            return true
        }
        var named = stat()
        let nowExists = fstatat(directory, "result.json", &named, AT_SYMLINK_NOFOLLOW) == 0
        let stillMissing = !nowExists && errno == ENOENT
        guard complete, fsync(output) == 0,
              (hadResult && nowExists && sameFile(existing, named)) || (!hadResult && stillMissing),
              renameat(directory, name, directory, "result.json") == 0, fsync(directory) == 0 else { throw GitHubUpdateError.storage }
    }

    public static func validatePlanShape(_ plan: GitHubInstallPlan, now: Date = Date()) throws {
        try plan.staged.manifest.validate()
        let age = now.timeIntervalSince(plan.createdAt), stage = plan.staged.directory.standardizedFileURL, target = plan.targetApp.standardizedFileURL
        guard plan.schema == 1, age >= -60, age <= 7 * 24 * 3600,
              plan.currentBuild >= 0, plan.staged.manifest.build > plan.currentBuild,
              [stage, target, plan.staged.appURL, plan.staged.archiveURL].allSatisfy({ $0.isFileURL && $0.host.map({ $0.isEmpty || $0 == "localhost" }) != false }),
              stage.lastPathComponent.hasPrefix("release-"), UUID(uuidString: String(stage.lastPathComponent.dropFirst(8))) != nil,
              plan.staged.archiveURL.standardizedFileURL.path == stage.appending(path: "update.zip").path,
              plan.staged.appURL.deletingLastPathComponent().standardizedFileURL.path == stage.appending(path: "unpacked").path,
              plan.staged.appURL.pathExtension == "app", target.pathExtension == "app",
              !target.path.hasPrefix(stage.path + "/"), !stage.path.hasPrefix(target.path + "/"), target.path != stage.path,
              !plan.staged.files.isEmpty, plan.staged.files.count <= 50_010,
              Set(plan.staged.files.map { $0.path.lowercased() }).count == plan.staged.files.count,
              plan.staged.files.allSatisfy({ GitHubUpdateManifest.safeRelative($0.path) && GitHubUpdateManifest.isSHA256($0.sha256) && $0.bytes >= 0 && $0.bytes <= 4_294_967_296 && $0.permissions <= 0o777 })
        else { throw GitHubUpdateInstallerError.invalidPlan }
    }

    public static func install(plan: GitHubInstallPlan, relaunch: Bool = true) async throws -> GitHubInstallReceipt {
        try validatePlanShape(plan); try Task.checkCancellation()
        let stage = try openDirectory(plan.staged.directory); defer { close(stage) }
        var stageStat = stat()
        guard fstat(stage, &stageStat) == 0, stageStat.st_uid == getuid(), stageStat.st_mode & 0o077 == 0 else { throw GitHubUpdateInstallerError.invalidPlan }
        let source = try openDirectory(plan.staged.appURL); defer { close(source) }
        let archiveHash = try GitHubUpdateVerifier.hashFile(plan.staged.archiveURL)
        guard archiveHash.sha256 == plan.staged.manifest.sha256,
              try GitHubUpdateVerifier.inventory(plan.staged.appURL) == plan.staged.files else { throw GitHubUpdateError.integrity }
        try await GitHubUpdateVerifier.verifyBundle(plan.staged.appURL, manifest: plan.staged.manifest)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        guard GitHubUpdateManifest.compare(plan.staged.manifest.minimumMacOS, "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)") != .orderedDescending else { throw GitHubUpdateError.incompatible }
        let targetInventory = try await verifyCurrentTarget(plan)
        let receipt = try await transact(source: plan.staged.appURL, target: plan.targetApp,
                                         expectedSource: plan.staged.files, expectedTarget: targetInventory,
                                         previousBuild: plan.currentBuild, installedBuild: plan.staged.manifest.build) { candidate in
            try await GitHubUpdateVerifier.verifyBundle(candidate, manifest: plan.staged.manifest)
        }
        if relaunch {
            do { _ = try await command("/usr/bin/open", ["-n", receipt.targetApp.path]) }
            catch { throw GitHubUpdateInstallerError.relaunchFailed }
        }
        return receipt
    }

    private static func verifyCurrentTarget(_ plan: GitHubInstallPlan) async throws -> [GitHubUpdateFile] {
        let fd = try openDirectory(plan.targetApp); defer { close(fd) }
        let files = try GitHubUpdateVerifier.inventory(plan.targetApp)
        guard let item = files.first(where: { $0.path == "Contents/Info.plist" }), item.bytes > 0, item.bytes <= 1_048_576,
              let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plan.targetApp.appending(path: "Contents/Info.plist")), format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == plan.staged.manifest.bundleIdentifier,
              (info["CFBundleVersion"] as? String).flatMap(Int.init) == plan.currentBuild,
              let version = info["CFBundleShortVersionString"] as? String,
              GitHubUpdateManifest.versionParts(version) != nil,
              GitHubUpdateManifest.compare(version, plan.staged.manifest.version) != .orderedDescending else { throw GitHubUpdateInstallerError.changedTarget }
        do { _ = try await command("/usr/bin/codesign", ["--verify", "--deep", "--strict", plan.targetApp.path]) }
        catch { throw GitHubUpdateError.signature }
        guard try GitHubUpdateVerifier.inventory(plan.targetApp) == files else { throw GitHubUpdateInstallerError.changedTarget }
        return files
    }

    /// Fixture-testable filesystem transaction; production supplies full bundle
    /// and codesign validation. The old bundle remains an intact backup.
    static func transact(source: URL, target: URL, expectedSource: [GitHubUpdateFile], expectedTarget: [GitHubUpdateFile],
                         previousBuild: Int, installedBuild: Int,
                         verify: @escaping @Sendable (URL) async throws -> Void) async throws -> GitHubInstallReceipt {
        let fm = FileManager.default, parentURL = target.deletingLastPathComponent().standardizedFileURL
        let parent = try openDirectory(parentURL); defer { close(parent) }
        guard faccessat(parent, ".", W_OK, 0) == 0 else { throw GitHubUpdateError.targetNotWritable }
        let targetFD = openat(parent, target.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard targetFD >= 0 else { throw GitHubUpdateInstallerError.changedTarget }; defer { close(targetFD) }
        let lock = openat(parent, ".sims-app-update.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw GitHubUpdateError.targetNotWritable }; defer { close(lock) }
        var lockStat = stat()
        guard fstat(lock, &lockStat) == 0, lockStat.st_mode & S_IFMT == S_IFREG,
              lockStat.st_uid == getuid(), lockStat.st_nlink == 1, lockStat.st_mode & 0o077 == 0,
              flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw GitHubUpdateInstallerError.busy }
        try Task.checkCancellation()
        guard sameDirectory(targetFD, parent: parent, name: target.lastPathComponent),
              try GitHubUpdateVerifier.inventory(target) == expectedTarget else { throw GitHubUpdateInstallerError.changedTarget }
        guard try GitHubUpdateVerifier.inventory(source) == expectedSource else { throw GitHubUpdateError.integrity }
        let containerName = ".SimsUpdateBackup-\(UUID().uuidString)"
        guard mkdirat(parent, containerName, 0o700) == 0 else { throw GitHubUpdateError.storage }
        let container = openat(parent, containerName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard container >= 0 else { throw GitHubUpdateError.storage }; defer { close(container) }
        let containerURL = parentURL.appending(path: containerName, directoryHint: .isDirectory), backupURL = containerURL.appending(path: "Previous.app", directoryHint: .isDirectory)
        var keepContainer = false, exchanged = false
        defer { if !keepContainer && !exchanged && sameDirectory(container, parent: parent, name: containerName) { try? fm.removeItem(at: containerURL) } }
        try fm.copyItem(at: source, to: backupURL); try Task.checkCancellation()
        guard try GitHubUpdateVerifier.inventory(backupURL) == expectedSource else { throw GitHubUpdateError.integrity }
        try await verify(backupURL)
        let replacement = openat(container, "Previous.app", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard replacement >= 0 else { throw GitHubUpdateError.storage }; defer { close(replacement) }
        guard sameDirectory(targetFD, parent: parent, name: target.lastPathComponent),
              sameDirectory(replacement, parent: container, name: "Previous.app"), sameDirectory(container, parent: parent, name: containerName),
              try GitHubUpdateVerifier.inventory(target) == expectedTarget,
              try GitHubUpdateVerifier.inventory(backupURL) == expectedSource else { throw GitHubUpdateInstallerError.changedTarget }
        try Task.checkCancellation()
        guard renameatx_np(parent, target.lastPathComponent, container, "Previous.app", UInt32(RENAME_SWAP)) == 0 else { throw GitHubUpdateInstallerError.replacementFailed }
        exchanged = true
        do {
            guard sameDirectory(replacement, parent: parent, name: target.lastPathComponent),
                  sameDirectory(targetFD, parent: container, name: "Previous.app"),
                  try GitHubUpdateVerifier.inventory(target) == expectedSource,
                  try GitHubUpdateVerifier.inventory(backupURL) == expectedTarget else { throw GitHubUpdateError.integrity }
            try await verify(target)
            guard fsync(parent) == 0, fsync(container) == 0 else { throw GitHubUpdateError.storage }
            keepContainer = true
        } catch {
            // Cancellation after exchange restores the previous app too.
            guard sameDirectory(replacement, parent: parent, name: target.lastPathComponent),
                  sameDirectory(targetFD, parent: container, name: "Previous.app"),
                  renameatx_np(parent, target.lastPathComponent, container, "Previous.app", UInt32(RENAME_SWAP)) == 0,
                  sameDirectory(targetFD, parent: parent, name: target.lastPathComponent) else {
                keepContainer = true; throw GitHubUpdateInstallerError.rollbackFailed
            }
            exchanged = false; _ = fsync(parent); _ = fsync(container); throw error
        }
        return GitHubInstallReceipt(targetApp: target, backupApp: backupURL, previousBuild: previousBuild, installedBuild: installedBuild)
    }

    /// Open from /; no path component can redirect the installation via a link.
    static func openDirectory(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.path.hasPrefix("/"), url.path == url.standardizedFileURL.path else { throw GitHubUpdateInstallerError.invalidPlan }
        // Foundation normalizes these sealed macOS aliases even after
        // resolvingSymlinksInPath(). Walk their fixed real directories instead.
        var path = url.path
        for alias in ["/var", "/tmp"] where path == alias || path.hasPrefix(alias + "/") { path = "/private" + path; break }
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw GitHubUpdateError.storage }
        for component in path.split(separator: "/") {
            if component == "." || component == ".." { close(descriptor); throw GitHubUpdateInstallerError.invalidPlan }
            let next = openat(descriptor, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let saved = errno; close(descriptor); errno = saved
            guard next >= 0 else { throw GitHubUpdateInstallerError.invalidPlan }; descriptor = next
        }
        return descriptor
    }
    static func sameDirectory(_ fd: Int32, parent: Int32, name: String) -> Bool {
        var opened = stat(), named = stat()
        return fstat(fd, &opened) == 0 && fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
            named.st_mode & S_IFMT == S_IFDIR && opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
    }
    private static func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode && a.st_size == b.st_size &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }
}

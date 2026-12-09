import Foundation
import CryptoKit
import Darwin
import zlib

public enum GitHubUpdateError: Error, Sendable, Equatable {
    case invalidRepository, invalidRelease, invalidManifest, incompatible, network(Int), rateLimited
    case integrity, unsafeArchive, invalidBundle, signature, storage, downloadTooLarge, targetNotWritable
}

public struct GitHubRepository: Sendable, Equatable, Codable {
    public let owner: String
    public let name: String
    public var canonical: String { "\(owner)/\(name)" }
    public var webURL: URL { URL(string: "https://github.com/\(canonical)")! }
    public init(_ text: String) throws {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String
        if input.hasPrefix("https://") {
            guard let url = URLComponents(string: input), url.scheme == "https", url.host?.lowercased() == "github.com",
                  url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
                  !url.percentEncodedPath.contains("%") else { throw GitHubUpdateError.invalidRepository }
            path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        } else { path = input }
        var parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { throw GitHubUpdateError.invalidRepository }
        if parts[1].hasSuffix(".git") { parts[1].removeLast(4) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard parts.allSatisfy({ !$0.isEmpty && $0.count <= 100 && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains) }),
              !parts[0].contains("."), !parts[0].contains("_") else { throw GitHubUpdateError.invalidRepository }
        owner = parts[0]; name = parts[1]
    }
    func api(_ suffix: String) -> URL { URL(string: "https://api.github.com/repos/\(canonical)/\(suffix)")! }
}

public struct GitHubUpdateManifest: Codable, Sendable, Equatable {
    public let schema: Int
    public let version: String
    public let build: Int
    public let bundleIdentifier: String
    public let minimumMacOS: String
    public let architecture: String
    public let asset: String
    public let sha256: String
    public let components: [String: String]
    public let requiredFiles: [String]
    public func validate() throws {
        guard schema == 1, build > 0, build < Int.max / 2,
              Self.versionParts(version) != nil, Self.versionParts(minimumMacOS) != nil,
              bundleIdentifier == "dev.porttoios.mac", architecture == "arm64",
              asset.hasSuffix(".zip"), asset.count <= 150, Self.safeRelative(asset), !asset.contains("/"),
              Self.isSHA256(sha256), Set(components.keys) == Set(["app", "runtime", "profiles", "tools", "fixes"]),
              components.values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 && !$0.contains(where: { $0.isNewline }) }),
              components["app"] == version,
              !requiredFiles.isEmpty, requiredFiles.count <= 512,
              Set(requiredFiles.map { $0.lowercased() }).count == requiredFiles.count,
              requiredFiles.allSatisfy({ Self.safeRelative($0) && $0.hasPrefix("Contents/") }),
              Set(requiredFiles).isSuperset(of: ["Contents/Info.plist", "Contents/MacOS/sims", "Contents/MacOS/SimsUpdateInstaller", "Contents/Resources/MacModes/controller/sims4_modes", "Contents/Resources/Sims4/profile.json", "Contents/Resources/Sims4/runtime.zip", "Contents/Resources/Sims4/SimsPackManifest.json"]),
              requiredFiles.contains(where: { $0.hasPrefix("Contents/Resources/MacModes/profiles/") && $0.hasSuffix(".json") })
        else { throw GitHubUpdateError.invalidManifest }
    }
    static func safeRelative(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count < 4096 && !path.hasPrefix("/") && !path.contains("\\") && !path.contains(":") &&
        !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) &&
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
    static func isSHA256(_ value: String) -> Bool { value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    static func versionParts(_ value: String) -> [Int]? {
        let fields = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(fields.count), fields.allSatisfy({ !$0.isEmpty && $0.count < 10 && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let numbers = fields.compactMap { Int($0) }; return numbers.count == fields.count ? numbers : nil
    }
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = versionParts(lhs) ?? [], b = versionParts(rhs) ?? []
        for i in 0..<max(a.count, b.count) { let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0; if x != y { return x < y ? .orderedAscending : .orderedDescending } }
        return .orderedSame
    }
}

public struct GitHubReleaseCandidate: Sendable {
    public let repository: GitHubRepository
    public let releaseID: Int
    public let tag: String
    public let releaseURL: URL
    public let notes: String
    public let manifest: GitHubUpdateManifest
    public let assetID: Int
    public let assetBytes: Int64
    public let assetDigest: String?
}
public enum GitHubUpdateCheck: Sendable {
    case current, unavailable, available(GitHubReleaseCandidate), incompatible(GitHubReleaseCandidate)
}
public struct GitHubUpdateFile: Codable, Sendable, Equatable {
    public let path: String
    public let bytes: Int64
    public let permissions: UInt16
    public let sha256: String
    public let symlinkTarget: String?
    public init(path: String, bytes: Int64, permissions: UInt16, sha256: String, symlinkTarget: String? = nil) {
        self.path = path; self.bytes = bytes; self.permissions = permissions; self.sha256 = sha256; self.symlinkTarget = symlinkTarget
    }
}
public struct GitHubStagedUpdate: Codable, Sendable {
    public let directory: URL
    public let appURL: URL
    public let archiveURL: URL
    public let manifest: GitHubUpdateManifest
    public let files: [GitHubUpdateFile]
}
public struct GitHubInstallPlan: Codable, Sendable {
    public let schema: Int
    public let staged: GitHubStagedUpdate
    public let targetApp: URL
    public let currentBuild: Int
    public let createdAt: Date
    public init(staged: GitHubStagedUpdate, targetApp: URL, currentBuild: Int) {
        schema = 1; self.staged = staged; self.targetApp = targetApp; self.currentBuild = currentBuild; createdAt = Date()
    }
}

private struct GitHubAPIRelease: Decodable {
    let id: Int; let tag_name: String; let draft: Bool; let prerelease: Bool; let body: String?
    let assets: [GitHubAPIAsset]
}
private struct GitHubAPIAsset: Decodable {
    let id: Int; let name: String; let size: Int64; let state: String; let digest: String?
}

private final class GitHubDownloadGuard: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let maximum: Int64
    private let lock = NSLock()
    private var exceeded = false
    var wasTooLarge: Bool { lock.withLock { exceeded } }
    init(maximum: Int64) { self.maximum = maximum }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > maximum || totalBytesExpectedToWrite > maximum { lock.withLock { exceeded = true }; downloadTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, Self.allowed(url) else { completionHandler(nil); return }
        var safe = request; safe.setValue(nil, forHTTPHeaderField: "Authorization"); safe.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(safe)
    }
    static func allowed(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil, let host = url.host?.lowercased() else { return false }
        return host == "api.github.com" || host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }
}

public actor GitHubUpdateService {
    private let session: URLSession
    public static let manifestName = "sims-update.json"
    public init(session: URLSession? = nil) {
        if let session { self.session = session } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil; config.urlCredentialStorage = nil; config.urlCache = nil
            config.httpShouldSetCookies = false; config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 45; config.timeoutIntervalForResource = 1800
            self.session = URLSession(configuration: config)
        }
    }
    private func request(_ url: URL, binary: Bool = false) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(binary ? "application/octet-stream" : "application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Sims-App-Updater", forHTTPHeaderField: "User-Agent")
        return request
    }
    private func status(_ response: URLResponse) throws -> Int {
        guard let response = response as? HTTPURLResponse, let url = response.url, GitHubDownloadGuard.allowed(url) else { throw GitHubUpdateError.invalidRelease }
        if response.statusCode == 429 || (response.statusCode == 403 && response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0") { throw GitHubUpdateError.rateLimited }
        return response.statusCode
    }
    private func boundedData(for request: URLRequest, maximum: Int) async throws -> (Data, URLResponse) {
        let (stream, response) = try await session.bytes(for: request, delegate: GitHubDownloadGuard(maximum: Int64(maximum)))
        guard response.expectedContentLength <= maximum else { throw GitHubUpdateError.downloadTooLarge }
        var data = Data(); data.reserveCapacity(min(maximum, max(0, Int(response.expectedContentLength))))
        for try await byte in stream {
            guard data.count < maximum else { throw GitHubUpdateError.downloadTooLarge }
            data.append(byte)
            if data.count % 4096 == 0 { try Task.checkCancellation() }
        }
        return (data, response)
    }
    public func check(repository: GitHubRepository, currentBuild: Int, currentVersion: String, osVersion: String) async throws -> GitHubUpdateCheck {
        let (data, response) = try await boundedData(for: request(repository.api("releases/latest")), maximum: 2_097_152)
        let code = try status(response)
        if code == 404 { return .unavailable }
        guard code == 200 else { throw GitHubUpdateError.network(code) }
        guard data.count <= 2_097_152, let release = try? JSONDecoder().decode(GitHubAPIRelease.self, from: data),
              release.id > 0, !release.draft, !release.prerelease, !release.tag_name.isEmpty, release.tag_name.utf8.count <= 200,
              release.assets.count <= 1000, Set(release.assets.map(\.name)).count == release.assets.count,
              Set(release.assets.map(\.id)).count == release.assets.count else { throw GitHubUpdateError.invalidRelease }
        guard let descriptor = release.assets.first(where: { $0.name == Self.manifestName }), descriptor.id > 0, descriptor.state == "uploaded", descriptor.size > 0, descriptor.size <= 1_048_576 else { throw GitHubUpdateError.invalidManifest }
        let (manifestData, manifestResponse) = try await boundedData(for: request(repository.api("releases/assets/\(descriptor.id)"), binary: true), maximum: 1_048_576)
        guard try status(manifestResponse) == 200, manifestData.count == descriptor.size else { throw GitHubUpdateError.invalidManifest }
        try Self.verifyDigest(manifestData, expected: nil, apiDigest: descriptor.digest)
        guard let manifest = try? JSONDecoder().decode(GitHubUpdateManifest.self, from: manifestData) else { throw GitHubUpdateError.invalidManifest }
        try manifest.validate()
        guard let asset = release.assets.first(where: { $0.name == manifest.asset }), asset.id > 0, asset.id != descriptor.id,
              asset.state == "uploaded", asset.size > 0, asset.size <= 1_073_741_824 else { throw GitHubUpdateError.invalidManifest }
        if let digest = asset.digest { guard digest == "sha256:\(manifest.sha256)" else { throw GitHubUpdateError.integrity } }
        guard manifest.build > currentBuild, GitHubUpdateManifest.compare(manifest.version, currentVersion) != .orderedAscending else { return .current }
        let candidate = GitHubReleaseCandidate(repository: repository, releaseID: release.id, tag: release.tag_name,
            releaseURL: repository.webURL.appending(path: "releases"), notes: String((release.body ?? "").prefix(20_000)),
            manifest: manifest, assetID: asset.id, assetBytes: asset.size, assetDigest: asset.digest)
        guard GitHubUpdateManifest.versionParts(osVersion) != nil, GitHubUpdateManifest.compare(manifest.minimumMacOS, osVersion) != .orderedDescending else { return .incompatible(candidate) }
        return .available(candidate)
    }
    static func verifyDigest(_ data: Data, expected: String?, apiDigest: String?) throws {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let expected, expected != hash { throw GitHubUpdateError.integrity }
        if let apiDigest, apiDigest != "sha256:\(hash)" { throw GitHubUpdateError.integrity }
    }
    public func stage(_ candidate: GitHubReleaseCandidate, in directory: URL) async throws -> GitHubStagedUpdate {
        try candidate.manifest.validate()
        guard candidate.assetID > 0, candidate.assetBytes > 0, candidate.assetBytes <= 1_073_741_824 else { throw GitHubUpdateError.invalidRelease }
        let fm = FileManager.default
        let directory = directory.standardizedFileURL.resolvingSymlinksInPath()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stage = directory.appending(path: "release-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var keep = false
        defer { if !keep { try? fm.removeItem(at: stage) } }
        let guardDelegate = GitHubDownloadGuard(maximum: candidate.assetBytes)
        let temporary: URL; let response: URLResponse
        do { (temporary, response) = try await session.download(for: request(candidate.repository.api("releases/assets/\(candidate.assetID)"), binary: true), delegate: guardDelegate) }
        catch { if guardDelegate.wasTooLarge { throw GitHubUpdateError.downloadTooLarge }; throw error }
        defer { try? fm.removeItem(at: temporary) }
        guard try status(response) == 200 else { throw GitHubUpdateError.invalidRelease }
        try Task.checkCancellation()
        let archive = stage.appending(path: "update.zip")
        try fm.moveItem(at: temporary, to: archive)
        let file = try GitHubUpdateVerifier.hashFile(archive)
        guard file.bytes == candidate.assetBytes, file.sha256 == candidate.manifest.sha256,
              candidate.assetDigest == nil || candidate.assetDigest == "sha256:\(file.sha256)" else { throw GitHubUpdateError.integrity }
        let rootName = try GitHubUpdateVerifier.archiveRoot(archive)
        let unpacked = stage.appending(path: "unpacked", directoryHint: .isDirectory)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: false)
        _ = try await command("/usr/bin/ditto", ["-x", "-k", "--norsrc", "--noextattr", archive.path, unpacked.path])
        let app = unpacked.appending(path: rootName, directoryHint: .isDirectory)
        let roots = try fm.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: nil)
        guard roots.count == 1, roots[0].lastPathComponent == rootName else { throw GitHubUpdateError.unsafeArchive }
        try await GitHubUpdateVerifier.verifyBundle(app, manifest: candidate.manifest)
        let files = try GitHubUpdateVerifier.inventory(app)
        try Task.checkCancellation()
        keep = true
        return GitHubStagedUpdate(directory: stage, appURL: app, archiveURL: archive, manifest: candidate.manifest, files: files)
    }
}

public enum GitHubUpdateVerifier {
    public static func hashFile(_ url: URL) throws -> GitHubUpdateFile {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw GitHubUpdateError.storage }
        defer { close(fd) }
        var before = stat(), after = stat(), named = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size >= 0 else { throw GitHubUpdateError.storage }
        var hash = SHA256(), buffer = [UInt8](repeating: 0, count: 262_144), bytes: Int64 = 0
        while true {
            try Task.checkCancellation()
            let amount = read(fd, &buffer, buffer.count)
            if amount < 0 && errno == EINTR { continue }
            guard amount >= 0 else { throw GitHubUpdateError.storage }
            if amount == 0 { break }
            hash.update(data: buffer.withUnsafeBytes { Data($0.prefix(amount)) }); bytes += Int64(amount)
        }
        guard fstat(fd, &after) == 0, lstat(url.path, &named) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              named.st_dev == after.st_dev, named.st_ino == after.st_ino, named.st_mode & S_IFMT == S_IFREG, bytes == after.st_size else { throw GitHubUpdateError.integrity }
        return GitHubUpdateFile(path: url.lastPathComponent, bytes: bytes, permissions: UInt16(after.st_mode & 0o777), sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
    public static func inventory(_ root: URL) throws -> [GitHubUpdateFile] {
        let fm = FileManager.default
        var rootStat = stat(); guard lstat(root.path, &rootStat) == 0, rootStat.st_mode & S_IFMT == S_IFDIR else { throw GitHubUpdateError.invalidBundle }
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        var enumerationFailed = false
        guard let walker = fm.enumerator(at: canonicalRoot, includingPropertiesForKeys: nil, options: [], errorHandler: { _, _ in enumerationFailed = true; return false }) else { throw GitHubUpdateError.storage }
        var result: [GitHubUpdateFile] = [], seen = Set<String>(), exactEntries = Set<String>(), total: Int64 = 0, links: [String: String] = [:]
        for case let enumerated as URL in walker {
            try Task.checkCancellation()
            // Foundation can spell the same temporary ancestor /var or /private/var.
            // Resolve only the parent: the final entry must remain available to lstat.
            let file = enumerated.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.appending(path: enumerated.lastPathComponent)
            guard file.path.hasPrefix(canonicalRoot.path + "/") else { throw GitHubUpdateError.unsafeArchive }
            let path = String(file.path.dropFirst(canonicalRoot.path.count + 1))
            guard GitHubUpdateManifest.safeRelative(path), seen.insert(path.lowercased()).inserted, seen.count <= 50_010 else { throw GitHubUpdateError.unsafeArchive }
            exactEntries.insert(path)
            var attributes = stat(); guard lstat(file.path, &attributes) == 0 else { throw GitHubUpdateError.storage }
            let type = attributes.st_mode & S_IFMT
            guard type == S_IFDIR || type == S_IFREG || type == S_IFLNK else { throw GitHubUpdateError.unsafeArchive }
            if type == S_IFLNK {
                let target = try fm.destinationOfSymbolicLink(atPath: file.path)
                let targetBytes = Data(target.utf8)
                links[path] = target
                result.append(.init(path: path, bytes: Int64(targetBytes.count), permissions: UInt16(attributes.st_mode & 0o777), sha256: SHA256.hash(data: targetBytes).map { String(format: "%02x", $0) }.joined(), symlinkTarget: target))
                // DirectoryEnumerator already avoids symlink descendants. Calling
                // skipDescendants here can skip the next real sibling directory.
            }
            if type == S_IFREG {
                let hash = try hashFile(file); total += hash.bytes
                guard total <= 4_294_967_296 else { throw GitHubUpdateError.downloadTooLarge }
                result.append(.init(path: path, bytes: hash.bytes, permissions: hash.permissions, sha256: hash.sha256))
            }
        }
        guard !enumerationFailed else { throw GitHubUpdateError.storage }
        guard !result.isEmpty else { throw GitHubUpdateError.invalidBundle }
        try validateLinks(links, entries: exactEntries)
        return result.sorted { $0.path < $1.path }
    }
    static func archiveRoot(_ url: URL) throws -> String {
        let names: [String]
        do { names = try ZIPDirectory.validateAndMarkUTF8(url, markUTF8: false, requireRegularEntries: false) }
        catch { throw GitHubUpdateError.unsafeArchive }
        var roots = Set<String>(), seen = Set<String>()
        for name in names {
            let path = name.hasSuffix("/") ? String(name.dropLast()) : name
            guard GitHubUpdateManifest.safeRelative(path), seen.insert(path.lowercased()).inserted, let root = path.split(separator: "/").first, root.hasSuffix(".app") else { throw GitHubUpdateError.unsafeArchive }
            roots.insert(String(root))
        }
        guard roots.count == 1, let root = roots.first else { throw GitHubUpdateError.unsafeArchive }
        // Update releases are deliberately ordinary ZIPs, not ZIP64 game archives.
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var total: UInt64 = 0
        func u32(_ i: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(data[i + $1]) << ($1 * 8) } }
        func u16(_ i: Int) -> Int { Int(data[i]) | Int(data[i + 1]) << 8 }
        guard data.count >= 22 else { throw GitHubUpdateError.unsafeArchive }
        var end: Int?
        for at in stride(from: data.count - 22, through: max(0, data.count - 65_557), by: -1) {
            if u32(at) == 0x06054b50, at + 22 + u16(at + 20) == data.count { end = at; break }
        }
        guard let end, u16(end + 10) != 65535, u32(end + 12) != .max, u32(end + 16) != .max else { throw GitHubUpdateError.unsafeArchive }
        let count = u16(end + 10), start = Int(u32(end + 16)), length = Int(u32(end + 12))
        guard start <= end, length <= end - start, count == names.count else { throw GitHubUpdateError.unsafeArchive }
        var cursor = start, ranges: [Range<Int>] = [], links: [String: String] = [:]
        for entryIndex in 0..<count {
            guard cursor <= start + length - 46, u32(cursor) == 0x02014b50 else { throw GitHubUpdateError.unsafeArchive }
            let recordLength = 46 + u16(cursor + 28) + u16(cursor + 30) + u16(cursor + 32)
            guard recordLength <= start + length - cursor, [0, 8].contains(u16(cursor + 10)) else { throw GitHubUpdateError.unsafeArchive }
            let size = u32(cursor + 24), compressed = u32(cursor + 20), offset = u32(cursor + 42)
            guard size != .max, compressed != .max, offset != .max else { throw GitHubUpdateError.downloadTooLarge }
            total += UInt64(size)
            guard total <= 4_294_967_296 else { throw GitHubUpdateError.downloadTooLarge }
            let local = Int(offset)
            guard local <= start - 30, u32(local) == 0x04034b50, u16(local + 8) == u16(cursor + 10) else { throw GitHubUpdateError.unsafeArchive }
            let payload = local + 30 + u16(local + 26) + u16(local + 28)
            guard payload <= start, Int(compressed) <= start - payload else { throw GitHubUpdateError.unsafeArchive }
            if u16(local + 6) & 8 == 0 {
                guard u32(local + 18) == compressed, u32(local + 22) == size, u32(local + 14) == u32(cursor + 16) else { throw GitHubUpdateError.unsafeArchive }
            }
            let fileType = (u32(cursor + 38) >> 16) & 0xf000
            guard [UInt32(0), 0x8000, 0x4000, 0xa000].contains(fileType) else { throw GitHubUpdateError.unsafeArchive }
            if fileType == 0xa000 {
                guard size > 0, size <= 1024, compressed <= 2048, !names[entryIndex].hasSuffix("/") else { throw GitHubUpdateError.unsafeArchive }
                let raw = Data(data[payload..<(payload + Int(compressed))])
                let target = try decodeLink(raw, method: u16(cursor + 10), expectedSize: Int(size))
                links[names[entryIndex]] = target
            }
            ranges.append(local..<(payload + Int(compressed)))
            cursor += recordLength
        }
        guard cursor == start + length else { throw GitHubUpdateError.unsafeArchive }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        for i in 1..<ranges.count { guard ranges[i - 1].upperBound <= ranges[i].lowerBound else { throw GitHubUpdateError.unsafeArchive } }
        var relativeLinks: [String: String] = [:]
        for (path, target) in links { relativeLinks[String(path.dropFirst(root.count + 1))] = target }
        let relativeEntries = Set(seen.filter { $0 != root.lowercased() }.map { String($0.dropFirst(root.count + 1)) })
        // Preserve case for exact target lookup while case-folded names above rule out ambiguity.
        let exactEntries = Set(names.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }.filter { $0 != root }.map { String($0.dropFirst(root.count + 1)) })
        guard relativeEntries.count == exactEntries.count else { throw GitHubUpdateError.unsafeArchive }
        try validateLinks(relativeLinks, entries: exactEntries)
        return root
    }
    private static func decodeLink(_ compressed: Data, method: Int, expectedSize: Int) throws -> String {
        let content: Data
        if method == 0 { content = compressed }
        else {
            var stream = z_stream(), output = [UInt8](repeating: 0, count: expectedSize + 1)
            guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw GitHubUpdateError.unsafeArchive }
            defer { inflateEnd(&stream) }
            let status = compressed.withUnsafeBytes { input in
                output.withUnsafeMutableBytes { destination in
                    stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                    stream.avail_in = uInt(input.count)
                    stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(destination.count)
                    return inflate(&stream, Z_FINISH)
                }
            }
            guard status == Z_STREAM_END, stream.total_out == expectedSize, stream.total_in == compressed.count else { throw GitHubUpdateError.unsafeArchive }
            content = Data(output.prefix(expectedSize))
        }
        guard content.count == expectedSize, let value = String(data: content, encoding: .utf8) else { throw GitHubUpdateError.unsafeArchive }
        return value
    }
    static func validateLinks(_ links: [String: String], entries: Set<String>) throws {
        func normalize(_ pieces: [String]) throws -> [String] {
            var value: [String] = []
            for piece in pieces {
                if piece == "." { continue }
                if piece == ".." { guard !value.isEmpty else { throw GitHubUpdateError.unsafeArchive }; value.removeLast() }
                else { guard !piece.isEmpty else { throw GitHubUpdateError.unsafeArchive }; value.append(piece) }
            }
            return value
        }
        for (path, target) in links {
            guard !path.isEmpty, !target.isEmpty, target.utf8.count <= 1024, !target.hasPrefix("/"), !target.contains("\\"), !target.contains(":"),
                  !target.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { throw GitHubUpdateError.unsafeArchive }
            // No archive entry may write through an alias directory during extraction.
            guard !entries.contains(where: { $0.hasPrefix(path + "/") }) else { throw GitHubUpdateError.unsafeArchive }
            var current = try normalize(path.split(separator: "/").dropLast().map(String.init) + target.split(separator: "/", omittingEmptySubsequences: false).map(String.init))
            var followed: Set<String> = [path]
            while true {
                var replaced = false
                for length in 1...max(1, current.count) {
                    guard length <= current.count else { break }
                    let prefix = current.prefix(length).joined(separator: "/")
                    if let next = links[prefix] {
                        guard followed.insert(prefix).inserted, followed.count <= 128 else { throw GitHubUpdateError.unsafeArchive }
                        current = try normalize(Array(current.prefix(length - 1)) + next.split(separator: "/", omittingEmptySubsequences: false).map(String.init) + Array(current.dropFirst(length)))
                        replaced = true; break
                    }
                }
                if !replaced { break }
            }
            let final = current.joined(separator: "/")
            guard !final.isEmpty, entries.contains(final) || entries.contains(where: { $0.hasPrefix(final + "/") }) else { throw GitHubUpdateError.unsafeArchive }
        }
    }
    public static func verifyBundle(_ app: URL, manifest: GitHubUpdateManifest) async throws {
        try manifest.validate()
        let files = try inventory(app)
        let paths = Set(files.filter { $0.symlinkTarget == nil }.map(\.path))
        guard Set(manifest.requiredFiles).isSubset(of: paths) else { throw GitHubUpdateError.invalidBundle }
        let infoURL = app.appending(path: "Contents/Info.plist")
        guard let size = files.first(where: { $0.path == "Contents/Info.plist" })?.bytes, size > 0, size < 1_048_576,
              let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == manifest.bundleIdentifier,
              info["CFBundleShortVersionString"] as? String == manifest.version,
              (info["CFBundleVersion"] as? String).flatMap(Int.init) == manifest.build,
              info["LSMinimumSystemVersion"] as? String == manifest.minimumMacOS,
              let executable = info["CFBundleExecutable"] as? String, GitHubUpdateManifest.safeRelative(executable), !executable.contains("/") else { throw GitHubUpdateError.invalidBundle }
        let executableURL = app.appending(path: "Contents/MacOS/\(executable)")
        guard try isARM64Executable(executableURL), files.contains(where: { $0.path == "Contents/MacOS/\(executable)" && $0.permissions & 0o111 != 0 }) else { throw GitHubUpdateError.invalidBundle }
        let inspection = try inspectBundle(app).inspection
        guard inspection.platform == "macOS", inspection.bundleID == manifest.bundleIdentifier, inspection.issues.isEmpty else { throw GitHubUpdateError.invalidBundle }
        do { _ = try await command("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) }
        catch { throw GitHubUpdateError.signature }
    }
    static func isARM64Executable(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let data = try handle.read(upToCount: 4096) ?? Data()
        guard data.count >= 32 else { return false }
        func u32(_ offset: Int, little: Bool) -> UInt32 {
            (0..<4).reduce(0) { $0 | UInt32(data[offset + $1]) << ((little ? $1 : 3 - $1) * 8) }
        }
        if u32(0, little: true) == 0xfeedfacf { return u32(4, little: true) == 0x0100000c && u32(12, little: true) == 2 }
        let magic = u32(0, little: false)
        guard magic == 0xcafebabe || magic == 0xcafebabf else { return false }
        let count = Int(u32(4, little: false)), stride = magic == 0xcafebabe ? 20 : 32
        guard count > 0, count <= 32, 8 + count * stride <= data.count else { return false }
        return (0..<count).contains { u32(8 + $0 * stride, little: false) == 0x0100000c }
    }
}

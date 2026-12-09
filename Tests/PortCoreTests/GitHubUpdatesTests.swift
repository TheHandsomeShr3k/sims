import Foundation
import CryptoKit
import Testing
@testable import PortCore

private struct UpdateHTTPStub: Sendable { let status: Int; let data: Data; var headers: [String: String] = [:] }
private final class UpdateHTTPStore: @unchecked Sendable {
    static let shared = UpdateHTTPStore()
    private let lock = NSLock()
    private var values: [String: UpdateHTTPStub] = [:]
    private var captured: [URLRequest] = []
    func set(_ url: URL, _ value: UpdateHTTPStub) { lock.withLock { values[url.absoluteString] = value } }
    func get(_ request: URLRequest) -> UpdateHTTPStub? { lock.withLock { captured.append(request); return values[request.url!.absoluteString] } }
    func requests(_ repository: GitHubRepository) -> [URLRequest] { lock.withLock { captured.filter { $0.url!.path.hasPrefix("/repos/\(repository.canonical)/") } } }
}
private final class UpdateURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let stub = UpdateHTTPStore.shared.get(request), let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Public GitHub release checks and update integrity")
struct GitHubUpdatesTests {
    private let files = ["Contents/Info.plist", "Contents/MacOS/sims", "Contents/MacOS/SimsUpdateInstaller", "Contents/Resources/MacModes/controller/sims4_modes", "Contents/Resources/MacModes/profiles/test.json", "Contents/Resources/Sims4/profile.json", "Contents/Resources/Sims4/runtime.zip", "Contents/Resources/Sims4/SimsPackManifest.json"]
    private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private func makeManifest(build: Int = 5, minimum: String = "14.0", sha: String = String(repeating: "a", count: 64)) -> GitHubUpdateManifest {
        .init(schema: 1, version: "0.5.0", build: build, bundleIdentifier: "dev.porttoios.mac", minimumMacOS: minimum, architecture: "arm64", asset: "sims-0.5.0-macOS.zip", sha256: sha,
            components: ["app": "0.5.0", "runtime": "1.33", "profiles": "1", "tools": "1", "fixes": "1.33"], requiredFiles: files)
    }
    private func fixture(manifest: GitHubUpdateManifest? = nil, prerelease: Bool = false, draft: Bool = false, status: Int = 200, manifestDigest: String? = nil, zipDigest: String? = nil) throws -> (GitHubUpdateService, GitHubRepository) {
        let repo = try GitHubRepository("sample/test-\(UUID().uuidString)")
        let manifest = manifest ?? makeManifest()
        let data = try JSONEncoder().encode(manifest)
        let release: [String: Any] = ["id": 71, "tag_name": "v0.5.0", "draft": draft, "prerelease": prerelease, "body": "Release notes",
            "assets": [["id": 81, "name": "sims-update.json", "size": data.count, "state": "uploaded", "digest": manifestDigest ?? "sha256:\(digest(data))"],
                       ["id": 82, "name": manifest.asset, "size": 500, "state": "uploaded", "digest": zipDigest ?? "sha256:\(manifest.sha256)"]]]
        UpdateHTTPStore.shared.set(repo.api("releases/latest"), .init(status: status, data: try JSONSerialization.data(withJSONObject: release)))
        UpdateHTTPStore.shared.set(repo.api("releases/assets/81"), .init(status: 200, data: data))
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [UpdateURLProtocol.self]
        return (.init(session: URLSession(configuration: config)), repo)
    }
    @Test("Repository input cannot smuggle credentials, paths or query tokens")
    func repositoryValidation() throws {
        #expect(try GitHubRepository("https://github.com/sample/sims.git").canonical == "sample/sims")
        #expect(try GitHubRepository("sample/sims").canonical == "sample/sims")
        for invalid in ["https://fake.github.com/a/b", "https://user:secret@github.com/a/b", "http://github.com/a/b", "https://github.com/a/b?token=example", "https://github.com/a/b/tree/main", "a/../b", "a/b#fragment", "a/%2e%2e", "file:///tmp/repo", "a//b"] {
            #expect(throws: GitHubUpdateError.invalidRepository) { try GitHubRepository(invalid) }
        }
    }
    @Test("Stable release manifest is checked and never sends authentication")
    func stableRelease() async throws {
        let (service, repo) = try fixture()
        let result = try await service.check(repository: repo, currentBuild: 4, currentVersion: "0.4.0", osVersion: "14.0")
        guard case .available(let candidate) = result else { Issue.record("Expected available stable release"); return }
        #expect(candidate.manifest.build == 5); #expect(candidate.assetID == 82)
        let requests = UpdateHTTPStore.shared.requests(repo)
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil && $0.value(forHTTPHeaderField: "Cookie") == nil })
        #expect(requests[1].value(forHTTPHeaderField: "Accept") == "application/octet-stream")
    }
    @Test("Draft and prerelease responses are not installable")
    func unstableRejected() async throws {
        for draft in [false, true] {
            let (service, repo) = try fixture(prerelease: !draft, draft: draft)
            await #expect(throws: GitHubUpdateError.invalidRelease) { try await service.check(repository: repo, currentBuild: 4, currentVersion: "0.4.0", osVersion: "14.0") }
        }
    }
    @Test("Missing public release is represented honestly")
    func missingRelease() async throws {
        let (service, repo) = try fixture(status: 404)
        guard case .unavailable = try await service.check(repository: repo, currentBuild: 4, currentVersion: "0.4.0", osVersion: "14.0") else { Issue.record("Missing release was not reported"); return }
        #expect(UpdateHTTPStore.shared.requests(repo).count == 1)
    }
    @Test("Same or older build is not offered")
    func noDowngrade() async throws {
        let (service, repo) = try fixture(manifest: makeManifest(build: 4))
        guard case .current = try await service.check(repository: repo, currentBuild: 4, currentVersion: "0.4.0", osVersion: "14.0") else { Issue.record("Build downgrade allowed"); return }
        let (service2, repo2) = try fixture()
        guard case .current = try await service2.check(repository: repo2, currentBuild: 4, currentVersion: "0.6.0", osVersion: "14.0") else { Issue.record("Version downgrade allowed"); return }
    }
    @Test("OS incompatibility is not a successful update")
    func osBoundary() async throws {
        let (service, repo) = try fixture(manifest: makeManifest(minimum: "27.2"))
        guard case .incompatible = try await service.check(repository: repo, currentBuild: 4, currentVersion: "0.4.0", osVersion: "14.0") else { Issue.record("Incompatible OS accepted"); return }
    }
    @Test("Both GitHub manifest and archive digest mismatches fail")
    func digestChecks() async throws {
        for mismatch in [true, false] {
            let wrong = "sha256:" + String(repeating: "0", count: 64)
            let (service, repo) = try fixture(manifestDigest: mismatch ? wrong : nil, zipDigest: mismatch ? nil : wrong)
            await #expect(throws: GitHubUpdateError.integrity) { try await service.check(repository: repo, currentBuild: 4, currentVersion: "0.4.0", osVersion: "14.0") }
        }
        #expect(throws: GitHubUpdateError.integrity) { try GitHubUpdateService.verifyDigest(Data("tampered".utf8), expected: String(repeating: "a", count: 64), apiDigest: nil) }
    }
    @Test("Rate limiting is actionable and does not claim current")
    func rateLimit() async throws {
        let (service, repo) = try fixture(status: 429)
        await #expect(throws: GitHubUpdateError.rateLimited) { try await service.check(repository: repo, currentBuild: 4, currentVersion: "0.4.0", osVersion: "14.0") }
    }
    @Test("Manifest must describe all components and required files")
    func fullManifestRequired() throws {
        let valid = makeManifest(); try valid.validate()
        let data = try JSONEncoder().encode(valid)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["components"] = ["app": "0.5.0"]
        let invalid = try JSONDecoder().decode(GitHubUpdateManifest.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(throws: GitHubUpdateError.invalidManifest) { try invalid.validate() }
    }
    @Test("Archive preflight rejects traversal, aliases and multiple apps")
    func archiveGuards() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false); defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appending(path: "fixture.zip")
        for paths in [["../sims.app/Contents/data"], ["/sims.app/Contents/data"], ["sims.app/a", "sims.app/A"], ["sims.app/a", "other.app/a"], ["sims.app/a/../escape"]] {
            try makeZIP(paths.map { ($0, Data("x".utf8), UInt32(0o100644)) }).write(to: zip)
            #expect(throws: GitHubUpdateError.unsafeArchive) { try GitHubUpdateVerifier.archiveRoot(zip) }
        }
        try makeZIP([("sims.app/Contents/data", Data("x".utf8), 0o100644)]).write(to: zip)
        #expect(try GitHubUpdateVerifier.archiveRoot(zip) == "sims.app")
    }
    @Test("Framework aliases stay contained and cannot redirect extraction")
    func frameworkLinks() throws {
        let entries: Set<String> = ["Contents/F.framework/Versions/A/F", "Contents/F.framework/Versions/Current", "Contents/F.framework/F"]
        let safe = ["Contents/F.framework/Versions/Current": "A", "Contents/F.framework/F": "Versions/Current/F"]
        try GitHubUpdateVerifier.validateLinks(safe, entries: entries)
        for bad in [["Contents/F.framework/F": "/tmp/outside"], ["Contents/F.framework/F": "../../../outside"], ["Contents/F.framework/F": "F"], ["Contents/F.framework/F": "missing"]] {
            #expect(throws: GitHubUpdateError.unsafeArchive) { try GitHubUpdateVerifier.validateLinks(bad, entries: entries) }
        }
        #expect(throws: GitHubUpdateError.unsafeArchive) { try GitHubUpdateVerifier.validateLinks(safe, entries: entries.union(["Contents/F.framework/Versions/Current/Injected"])) }
    }
    @Test("Stored symlink targets are verified before extraction")
    func zipSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false); defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appending(path: "links.zip")
        try makeZIP([("sims.app/Contents/real", Data("x".utf8), 0o100644), ("sims.app/Contents/link", Data("real".utf8), 0o120777)]).write(to: zip)
        #expect(try GitHubUpdateVerifier.archiveRoot(zip) == "sims.app")
        try makeZIP([("sims.app/Contents/link", Data("../../../outside".utf8), 0o120777)]).write(to: zip)
        #expect(throws: GitHubUpdateError.unsafeArchive) { try GitHubUpdateVerifier.archiveRoot(zip) }
    }
    private func makeZIP(_ entries: [(String, Data, UInt32)]) -> Data {
        var local = Data(), central = Data()
        func le<T: FixedWidthInteger>(_ x: T) -> Data { var value = x.littleEndian; return withUnsafeBytes(of: &value) { Data($0) } }
        for (name, payload, mode) in entries {
            let bytes = Data(name.utf8), offset = UInt32(local.count), size = UInt32(payload.count)
            local += le(UInt32(0x04034b50)); local += le(UInt16(20)); local += le(UInt16(0x800)); local += le(UInt16(0)); local += le(UInt32(0)); local += le(UInt32(0)); local += le(size); local += le(size); local += le(UInt16(bytes.count)); local += le(UInt16(0)); local += bytes; local += payload
            central += le(UInt32(0x02014b50)); central += le(UInt16(0x0314)); central += le(UInt16(20)); central += le(UInt16(0x800)); central += le(UInt16(0)); central += le(UInt32(0)); central += le(UInt32(0)); central += le(size); central += le(size); central += le(UInt16(bytes.count)); central += le(UInt16(0)); central += le(UInt16(0)); central += le(UInt16(0)); central += le(UInt16(0)); central += le(mode << 16); central += le(offset); central += bytes
        }
        let offset = UInt32(local.count); local += central
        local += le(UInt32(0x06054b50)); local += le(UInt16(0)); local += le(UInt16(0)); local += le(UInt16(entries.count)); local += le(UInt16(entries.count)); local += le(UInt32(central.count)); local += le(offset); local += le(UInt16(0))
        return local
    }
}

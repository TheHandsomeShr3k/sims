import Foundation
import CryptoKit
import Testing
@testable import PortCore

@Suite("Supported Sims content assembly")
struct SimsBuildTests {
    private func makeSUT() -> PortEngine { PortEngine() }

    @Test("Export embeds validated display and touch preferences only in a capable runtime", .timeLimit(.minutes(1)))
    func exportsCompanionPreferences() async throws {
        let fixture = try SimsFixture(); defer { fixture.remove() }
        let engine = makeSUT()
        var preferences = CompanionPreferences()
        preferences.phoneSize = 0.9; preferences.padSize = 1.1; preferences.zoom = 1.5
        let oldProfile = try await engine.loadSimsProfile(at: fixture.profile)
        let oldPlan = try await engine.planSimsRuntime(profile: oldProfile)
        let output = fixture.root.appendingPathComponent("Configured.app")
        await #expect(throws: PortError.self) {
            try await engine.buildSimsApp(plan: oldPlan, to: output, preferences: preferences, onProgress: { _ in })
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        let infoURL = fixture.root.appendingPathComponent("template/Payload/TheSims4.app/Info.plist")
        var info = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil) as? [String: Any])
        info["SimsCompanionSettings"] = true
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: infoURL)
        try fixture.refreshProfile()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let plan = try await engine.planSimsRuntime(profile: profile)
        let receipt = try await engine.buildSimsApp(plan: plan, to: output, preferences: preferences, onProgress: { _ in })
        let saved = try JSONDecoder().decode(CompanionPreferences.self, from: Data(contentsOf: receipt.appURL.appendingPathComponent("BobaSettings.json")))
        #expect(saved == preferences)
        #expect(!(try await engine.inspect(app: receipt.appURL)).hasSignature)
    }

    @Test("A verified mode-specific UI variant exports its actual base-data manifest", .timeLimit(.minutes(1)))
    func exportsVerifiedBaseVariant() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        let file = fixture.mac.appending(path: "Contents/Data/Client/base.package")
        let original = try Data(contentsOf: file)
        var offline = original
        offline.append(contentsOf: [1, 2, 3, 4])
        let profileURL = fixture.profile.appending(path: "profile.json")
        var metadata = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: profileURL)) as? [String: Any])
        metadata["baseDataFileVariants"] = [original, offline].map { bytes in
            ["path": "Client/base.package", "bytes": bytes.count,
             "header12": bytes.prefix(12).map { String(format: "%02x", $0) }.joined(),
             "sha256": fixture.digest(bytes)] as [String: Any]
        }
        try JSONSerialization.data(withJSONObject: metadata).write(to: profileURL)
        try offline.write(to: file)
        let engine = makeSUT()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        let plan = try await engine.planSimsBuild(source: source, selectedPackIDs: [], profile: profile)
        let output = fixture.root.appending(path: "variant.ipa")
        _ = try await engine.buildSims(plan: plan, to: output, onProgress: { _ in })
        let app = try fixture.unpack(output, name: "variant")
        let manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: app.appending(path: "GameData/PortToIosDataManifest.json"))) as? [String: Any])
        let entries = try #require(manifest["files"] as? [[String: Any]])
        let entry = try #require(entries.first { $0["path"] as? String == "Client/base.package" })
        #expect(entry["bytes"] as? Int == offline.count)
        #expect(entry.count == 3)
        #expect(try Data(contentsOf: app.appending(path: "GameData/Content/Data/Client/base.package")) == offline)
        // Same size and DBPF header cannot authorize an unknown modification.
        offline[20] ^= 1
        try offline.write(to: file)
        await #expect(throws: PortError.self) { try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile) }
        try original.write(to: file)
        let originalSource = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        #expect(originalSource.baseByteCount == source.baseByteCount - 4)
    }

    @Test("Compatible native packs absent from the pinned inventory are discovered and embedded", .timeLimit(.minutes(1)))
    func discoversAdditionalPacks() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        _ = try fixture.addDynamicPair(id: "EP02")
        let placeholder = try fixture.addDynamicPair(id: "GP01")
        try fixture.addDeltaOnlyManifest(id: "GP01", nativeEnum: 4, delta: placeholder.delta)
        // A formerly Delta-only inventory entry may acquire a newer compatible
        // complete pair. Its old placeholder hash must not become an allowlist.
        try Data("Priority 200\nPackedFile *.package\n".utf8).write(to: fixture.mac.appending(path: "Contents/Delta/GP01/ResourceClient.cfg"))
        let engine = PortEngine()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        let discovered = source.packs.filter { $0.origin == .discovered && $0.valid }
        #expect(Set(discovered.map(\.id)) == Set(["EP02", "GP01"]))
        #expect(source.packs.first { $0.id == "EP01" }?.origin == .pinned)
        let plan = try await engine.planSimsBuild(source: source, selectedPackIDs: ["EP02", "GP01"], profile: profile)
        let output = fixture.root.appending(path: "discovered.ipa")
        let receipt = try await engine.buildSims(plan: plan, to: output, onProgress: { _ in })
        #expect(receipt.selectedPackIDs == ["EP02", "GP01"])
        #expect(receipt.contentFileCount == 22)
        let app = try fixture.unpack(output, name: "discovered")
        for item in plan.files {
            #expect(try Data(contentsOf: app.appending(path: "GameData/Content/" + item.relativeDestination)) == Data(contentsOf: item.sourceURL))
        }
        #expect(!FileManager.default.fileExists(atPath: app.appending(path: "GameData/Content/The Sims 4 Packs/EP01").path))
        #expect(try Data(contentsOf: app.appending(path: "GameData/SimsPackManifest.json")) == Data(contentsOf: fixture.profile.appending(path: "SimsPackManifest.json")))
        #expect(try fixture.stageDirectories().isEmpty)
    }

    @Test("Unknown native IDs, missing halves, wrong versions and broken DBPF indexes stay visible but unselectable")
    func incompatibleDiscoveryIsRejected() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        _ = try fixture.addDynamicPair(id: "EP02")
        _ = try fixture.addDynamicPair(id: "EP99")
        let engine = PortEngine()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        var source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        #expect(source.packs.first { $0.id == "EP99" }?.origin == .unsupported)
        #expect(source.packs.first { $0.id == "EP99" }?.valid == false)
        await #expect(throws: PortError.self) { try await engine.planSimsBuild(source: source, selectedPackIDs: ["EP99"], profile: profile) }
        let delta = fixture.mac.appending(path: "Contents/Delta/EP02")
        try FileManager.default.removeItem(at: delta)
        source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        #expect(source.packs.first { $0.id == "EP02" }?.valid == false)
        _ = try fixture.addDynamicPair(id: "EP02", baseVersion: "1.130.0.0")
        source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        #expect(source.packs.first { $0.id == "EP02" }?.valid == false)
        #expect(source.packs.first { $0.id == "EP02" }?.issues.contains { $0.contains("1.130.0.0") && $0.contains("1.129.39.1230") } == true)
        _ = try fixture.addDynamicPair(id: "EP02")
        let package = fixture.packs.appending(path: "EP02/ClientFullBuild0.package")
        var bytes = try Data(contentsOf: package)
        for index in 64..<72 { bytes[index] = 0xff }
        try bytes.write(to: package)
        source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        #expect(source.packs.first { $0.id == "EP02" }?.valid == false)
        await #expect(throws: PortError.self) { try await engine.planSimsBuild(source: source, selectedPackIDs: ["EP02"], profile: profile) }
        // A pinned pack never escapes its fixed inventory by using discovery.
        try Data("Priority 200\nPackedFile *.package\n".utf8).write(to: fixture.packs.appending(path: "EP01/ResourceClient.cfg"))
        source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        #expect(source.packs.first { $0.id == "EP01" }?.origin == .pinned)
        #expect(source.packs.first { $0.id == "EP01" }?.valid == false)
    }

    @Test("Renaming a different pack to a supported ID does not make it compatible")
    func renamedPackIdentityIsRejected() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        _ = try fixture.addDynamicPair(id: "EP02")
        try FileManager.default.moveItem(at: fixture.packs.appending(path: "EP02"), to: fixture.packs.appending(path: "GP01"))
        try FileManager.default.moveItem(at: fixture.mac.appending(path: "Contents/Delta/EP02"), to: fixture.mac.appending(path: "Contents/Delta/GP01"))
        let engine = PortEngine()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        let renamed = source.packs.first { $0.id == "GP01" }
        #expect(renamed?.origin == .discovered)
        #expect(renamed?.valid == false)
        await #expect(throws: PortError.self) { try await engine.planSimsBuild(source: source, selectedPackIDs: ["GP01"], profile: profile) }
    }

    @Test("Discovered inventory is bound to the reviewed plan and requires a capable runtime")
    func dynamicPlanChangesAreDetected() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        _ = try fixture.addDynamicPair(id: "EP02")
        let engine = PortEngine()
        var profile = try await engine.loadSimsProfile(at: fixture.profile)
        var source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        var plan = try await engine.planSimsBuild(source: source, selectedPackIDs: ["EP02"], profile: profile)
        let metadata = fixture.packs.appending(path: "EP02/ResourceClient.cfg")
        let originalMetadata = try Data(contentsOf: metadata)
        try Data("Priority 200\nPackedFile *.package\n".utf8).write(to: metadata)
        await #expect(throws: PortError.self) { try await engine.buildSims(plan: plan, to: fixture.root.appending(path: "changed-config.ipa"), onProgress: { _ in }) }
        try originalMetadata.write(to: metadata)
        let package = fixture.packs.appending(path: "EP02/ClientFullBuild0.package")
        var bytes = try Data(contentsOf: package)
        bytes[80] = 1 // Still structurally valid, but the reviewed header changed.
        try bytes.write(to: package)
        await #expect(throws: PortError.self) { try await engine.buildSims(plan: plan, to: fixture.root.appending(path: "changed-header.ipa"), onProgress: { _ in }) }
        let runtime = fixture.root.appending(path: "template/Payload/TheSims4.app")
        var info = try fixture.info(runtime)
        info["PortToIosDynamicPacks"] = false
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: runtime.appending(path: "Info.plist"))
        try fixture.refreshProfile()
        profile = try await engine.loadSimsProfile(at: fixture.profile)
        source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        plan = try await engine.planSimsBuild(source: source, selectedPackIDs: ["EP02"], profile: profile)
        await #expect(throws: PortError.self) { try await engine.buildSims(plan: plan, to: fixture.root.appending(path: "unsupported-runtime.ipa"), onProgress: { _ in }) }
        #expect(try fixture.stageDirectories().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: "changed-config.ipa").path))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: "changed-header.ipa").path))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: "unsupported-runtime.ipa").path))
    }

    @Test("Embedded output contains byte-exact selected content and preserves every source", .timeLimit(.minutes(1)))
    func selectedContentIsReallyEmbedded() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        let sourceBefore = try fixture.snapshot(fixture.mac)
        let packsBefore = try fixture.snapshot(fixture.packs)
        let profileBefore = try fixture.snapshot(fixture.profile)
        let engine = PortEngine()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        #expect(source.gameVersion == "1.129.39.1230")
        #expect(source.packs.count == 2)
        #expect(source.packs.allSatisfy { $0.valid })
        let plan = try await engine.planSimsBuild(source: source, selectedPackIDs: ["EP01"], profile: profile)
        let output = fixture.root.appending(path: "selected.ipa")
        let events = ExportEventRecorder()
        let receipt = try await engine.buildSims(plan: plan, to: output, onProgress: { events.record($0) })
        let reported = events.snapshot()
        let dataEvents = reported.filter { $0.stage == "Datenübernahme" }
        let first = try #require(dataEvents.first)
        let last = try #require(dataEvents.last)
        #expect(first.completedBytes == 0)
        #expect(first.totalBytes == plan.contentByteCount)
        #expect(last.completedBytes == plan.contentByteCount)
        #expect(dataEvents.allSatisfy { $0.totalBytes == plan.contentByteCount })
        #expect(zip(dataEvents, dataEvents.dropFirst()).allSatisfy { ($0.completedBytes ?? -1) <= ($1.completedBytes ?? -1) })
        let copyIndex = try #require(reported.firstIndex { $0.stage == "Datenübernahme" })
        let packIndex = try #require(reported.firstIndex { $0.stage == "Verpacken" })
        let verifyIndex = try #require(reported.firstIndex { $0.stage == "Verifizieren" })
        #expect(copyIndex < packIndex && packIndex < verifyIndex)
        #expect(reported.filter { $0.stage == "Verpacken" }.allSatisfy { $0.totalBytes == nil })
        #expect(receipt.selectedPackIDs == ["EP01"])
        #expect(receipt.contentFileCount == 12)
        #expect(receipt.contentMode == .embedded)
        let app = try fixture.unpack(output, name: "selected")
        let content = app.appending(path: "GameData/Content")
        for item in plan.files {
            #expect(try Data(contentsOf: content.appending(path: item.relativeDestination)) == Data(contentsOf: item.sourceURL))
        }
        #expect(!FileManager.default.fileExists(atPath: content.appending(path: "The Sims 4 Packs/SP01").path))
        #expect(!FileManager.default.fileExists(atPath: content.appending(path: "Delta/SP01").path))
        #expect(try fixture.info(app)["PortToIosBundledContent"] as? Bool == true)
        let inspection = try await engine.inspect(app: app)
        #expect(inspection.isDeviceIOS)
        #expect(!inspection.hasSignature)
        let records = try JSONSerialization.jsonObject(with: Data(contentsOf: content.appending(path: "PortToIosContentManifest.json"))) as? [String: Any]
        #expect((records?["files"] as? [[String: Any]])?.count == 12)
        #expect(try fixture.snapshot(fixture.mac) == sourceBefore)
        #expect(try fixture.snapshot(fixture.packs) == packsBefore)
        #expect(try fixture.snapshot(fixture.profile) == profileBefore)
        #expect(try fixture.stageDirectories().isEmpty)
    }

    @Test("Files mode exports without a Mac installation or embedded data", .timeLimit(.minutes(1)))
    func runtimeOnlyNeedsNoSource() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.mac)
        try FileManager.default.removeItem(at: fixture.packs)
        let engine = PortEngine()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let plan = try await engine.planSimsRuntime(profile: profile, localDisplayName: " Profiltest ")
        #expect(plan.localDisplayName == "Profiltest")
        #expect(plan.contentFileCount == 0)
        #expect(plan.contentByteCount == 0)
        #expect(plan.selectedPackIDs.isEmpty)
        let output = fixture.root.appending(path: "manual.ipa")
        let receipt = try await engine.buildSims(plan: plan, to: output, onProgress: { _ in })
        let app = try fixture.unpack(output, name: "manual")
        #expect(receipt.contentMode == .filesApp)
        #expect(receipt.contentFileCount == 0)
        #expect(!FileManager.default.fileExists(atPath: app.appending(path: "GameData/Content").path))
        #expect(try fixture.info(app)["PortToIosBundledContent"] as? Bool == false)
        #expect(try fixture.info(app)["SimsLocalDisplayName"] as? String == "Profiltest")
        #expect(try Data(contentsOf: app.appending(path: "GameData/SimsPackManifest.json")) == Data(contentsOf: fixture.profile.appending(path: "SimsPackManifest.json")))
        #expect(try fixture.stageDirectories().isEmpty)
    }

    @Test("Local display names trim, normalize and reject controls and oversized inputs")
    func localDisplayNameValidation() throws {
        #expect(try SimsLocalDisplayName.normalized("  e\u{301}  ") == "é")
        #expect(try SimsLocalDisplayName.normalized(String(repeating: "😀", count: 40)).unicodeScalars.count == 40)
        #expect(throws: PortError.self) { try SimsLocalDisplayName.normalized(" ") }
        #expect(throws: PortError.self) { try SimsLocalDisplayName.normalized(String(repeating: "😀", count: 41)) }
        #expect(throws: PortError.self) { try SimsLocalDisplayName.normalized("A\u{200B}B") }
        #expect(throws: PortError.self) { try SimsLocalDisplayName.normalized("A\nB") }
    }

    @Test("Invalid sources and incomplete selected packs are rejected")
    func sourceAndPackValidation() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        let engine = PortEngine()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let defaultURL = fixture.mac.appending(path: "Contents/Resources/Default.ini")
        let originalDefault = try Data(contentsOf: defaultURL)
        try Data("[Version]\ngameversion=0.0.0.0\n".utf8).write(to: defaultURL)
        await #expect(throws: PortError.self) { try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile) }
        try originalDefault.write(to: defaultURL)
        let missing = fixture.mac.appending(path: "Contents/Data/Client/base.package")
        let originalData = try Data(contentsOf: missing)
        try FileManager.default.removeItem(at: missing)
        await #expect(throws: (any Error).self) { try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile) }
        try originalData.write(to: missing)
        let packFile = fixture.packs.appending(path: "EP01/Version.ini")
        try Data("[Version]\npackversion=broken\nassetsversion=42\n".utf8).write(to: packFile)
        let invalid = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        #expect(invalid.packs.first { $0.id == "EP01" }?.valid == false)
        await #expect(throws: PortError.self) { try await engine.planSimsBuild(source: invalid, selectedPackIDs: ["EP01"], profile: profile) }
        let baseOnly = try await engine.planSimsBuild(source: invalid, selectedPackIDs: [], profile: profile)
        #expect(baseOnly.contentFileCount == 2)
        let manual = try await engine.planSimsBuild(source: invalid, selectedPackIDs: ["EP01"], profile: profile, contentMode: .filesApp)
        #expect(manual.selectedPackIDs.isEmpty)
        #expect(manual.contentFileCount == 0)
    }

    @Test("Existing output, changed profile, source links and cancellation leave no partial archive")
    func safeFailureAndCleanup() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        let engine = PortEngine()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        let plan = try await engine.planSimsBuild(source: source, selectedPackIDs: [], profile: profile)
        let output = fixture.root.appending(path: "existing.ipa")
        let existing = Data("preserved existing output".utf8)
        try existing.write(to: output)
        await #expect(throws: PortError.self) { try await engine.buildSims(plan: plan, to: output, onProgress: { _ in }) }
        #expect(try Data(contentsOf: output) == existing)
        let outside = fixture.root.appending(path: "outside.package")
        let data = fixture.mac.appending(path: "Contents/Data/Client/base.package")
        try FileManager.default.moveItem(at: data, to: outside)
        try FileManager.default.createSymbolicLink(at: data, withDestinationURL: outside)
        await #expect(throws: PortError.self) { try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile) }
        try FileManager.default.removeItem(at: data)
        try FileManager.default.moveItem(at: outside, to: data)
        let runtimePlan = try await engine.planSimsRuntime(profile: profile)
        let cancelledOutput = fixture.root.appending(path: "cancelled.ipa")
        let task = Task {
            try await engine.buildSims(plan: runtimePlan, to: cancelledOutput, onProgress: { _ in })
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: cancelledOutput.path))
        let profileURL = fixture.profile.appending(path: "profile.json")
        var object = try JSONSerialization.jsonObject(with: Data(contentsOf: profileURL)) as! [String: Any]
        object["runtimeUncompressedBytes"] = profile.metadata.runtimeUncompressedBytes + 1
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: profileURL)
        await #expect(throws: PortError.self) { try await engine.buildSims(plan: runtimePlan, to: fixture.root.appending(path: "changed.ipa"), onProgress: { _ in }) }
        // A newly loaded but inconsistent template reaches staging and must
        // remove that directory when its extracted byte count fails validation.
        let changedProfile = try await engine.loadSimsProfile(at: fixture.profile)
        let changedPlan = try await engine.planSimsRuntime(profile: changedProfile)
        let failedOutput = fixture.root.appending(path: "inconsistent.ipa")
        await #expect(throws: PortError.self) { try await engine.buildSims(plan: changedPlan, to: failedOutput, onProgress: { _ in }) }
        #expect(!FileManager.default.fileExists(atPath: failedOutput.path))
        #expect(try fixture.stageDirectories().isEmpty)
    }

    @Test("Unsigned app bundle matches the unpacked full IPA and includes selected packs", .timeLimit(.minutes(1)))
    func appBundleMatchesIPA() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        let engine = makeSUT()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        let plan = try await engine.planSimsBuild(source: source, selectedPackIDs: ["EP01", "SP01"], profile: profile)
        let appOutput = fixture.root.appending(path: "device.app")
        let appReceipt = try await engine.buildSimsApp(plan: plan, to: appOutput, onProgress: { _ in })
        let ipaOutput = fixture.root.appending(path: "device.ipa")
        _ = try await engine.buildSims(plan: plan, to: ipaOutput, onProgress: { _ in })
        let unpacked = try fixture.unpack(ipaOutput, name: "device")
        #expect(appReceipt.appURL == appOutput)
        #expect(appReceipt.selectedPackIDs == ["EP01", "SP01"])
        #expect(appReceipt.contentMode == .embedded)
        #expect(try fixture.snapshot(appOutput) == fixture.snapshot(unpacked))
        let inspection = try await engine.inspect(app: appOutput)
        #expect(inspection.isDeviceIOS)
        #expect(!inspection.hasSignature)
        for item in plan.files {
            #expect(try Data(contentsOf: appOutput.appending(path: "GameData/Content/" + item.relativeDestination)) == Data(contentsOf: item.sourceURL))
        }
        #expect(try fixture.stageDirectories().isEmpty)
    }

    @Test("Existing app output and changed source stay untouched with no staging residue")
    func appBuildRejectsExistingOutputAndChangedSource() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        let engine = makeSUT()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let source = try await engine.inspectSimsSource(macApp: fixture.mac, packsRoot: nil, profile: profile)
        let plan = try await engine.planSimsBuild(source: source, selectedPackIDs: ["EP01"], profile: profile)
        let output = fixture.root.appending(path: "existing.app")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let marker = output.appending(path: "keep")
        try Data("unchanged".utf8).write(to: marker)
        await #expect(throws: PortError.self) { try await engine.buildSimsApp(plan: plan, to: output, onProgress: { _ in }) }
        #expect(try Data(contentsOf: marker) == Data("unchanged".utf8))
        let mutated = fixture.mac.appending(path: "Contents/Data/Client/base.package")
        var bytes = try Data(contentsOf: mutated)
        bytes[0] ^= 0x7f // The reviewed DBPF header is pinned by the source inventory.
        try bytes.write(to: mutated)
        let changedOutput = fixture.root.appending(path: "changed.app")
        await #expect(throws: PortError.self) { try await engine.buildSimsApp(plan: plan, to: changedOutput, onProgress: { _ in }) }
        #expect(!FileManager.default.fileExists(atPath: changedOutput.path))
        #expect(try fixture.stageDirectories().isEmpty)
    }

    @Test("Cancellation after app staging begins leaves no output or work directory")
    func cancelledAppBuildCleansUp() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        let engine = makeSUT()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let plan = try await engine.planSimsRuntime(profile: profile)
        let output = fixture.root.appending(path: "cancelled.app")
        let task = Task {
            try await engine.buildSimsApp(plan: plan, to: output, onProgress: { event in
                if event.stage == "Runtime" { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try fixture.stageDirectories().isEmpty)
    }

    @Test("A destination created during app verification is never replaced")
    func appPublishRacePreservesNewDestination() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        let engine = makeSUT()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let plan = try await engine.planSimsRuntime(profile: profile)
        let output = fixture.root.appending(path: "raced.app")
        let marker = output.appending(path: "keep")
        await #expect(throws: PortError.self) {
            try await engine.buildSimsApp(plan: plan, to: output, onProgress: { event in
                if event.stage == "Verifizieren" {
                    try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
                    try? Data("other writer".utf8).write(to: marker)
                }
            })
        }
        #expect(try Data(contentsOf: marker) == Data("other writer".utf8))
        #expect(try fixture.stageDirectories().isEmpty)
    }

    @Test("Cancellation at app verification stops before atomic publication")
    func appVerificationCancellationCleansUp() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        let engine = makeSUT()
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let plan = try await engine.planSimsRuntime(profile: profile)
        let output = fixture.root.appending(path: "verify-cancel.app")
        let task = Task {
            try await engine.buildSimsApp(plan: plan, to: output, onProgress: { event in
                if event.stage == "Verifizieren" { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try fixture.stageDirectories().isEmpty)
    }

    @Test("App staging failure removes its work directory without publishing")
    func appBuildFailureAfterStagingCleansUp() async throws {
        let fixture = try SimsFixture()
        defer { fixture.remove() }
        let engine = makeSUT()
        let profileURL = fixture.profile.appending(path: "profile.json")
        var metadata = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: profileURL)) as? [String: Any])
        metadata["runtimeUncompressedBytes"] = (metadata["runtimeUncompressedBytes"] as! Int) + 1
        try JSONSerialization.data(withJSONObject: metadata).write(to: profileURL)
        let profile = try await engine.loadSimsProfile(at: fixture.profile)
        let plan = try await engine.planSimsRuntime(profile: profile)
        let output = fixture.root.appending(path: "invalid-runtime.app")
        await #expect(throws: PortError.self) { try await engine.buildSimsApp(plan: plan, to: output, onProgress: { _ in }) }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try fixture.stageDirectories().isEmpty)
    }
}

private struct SimsFixture {
    let root: URL
    var mac: URL { root.appending(path: "The Sims 4.app") }
    var packs: URL { root.appending(path: "The Sims 4 Packs") }
    var profile: URL { root.appending(path: "Sims4") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "PortToIosSimsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        do { try populate() } catch { remove(); throw error }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func write(_ data: Data, _ destination: URL) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination)
    }

    func populate() throws {
        let defaultINI = Data("[Version]\ngameversion=1.129.39.1230\n".utf8)
        let sourceMain = Data("synthetic approved Mac main; never executed".utf8)
        try write(defaultINI, mac.appending(path: "Contents/Resources/Default.ini"))
        try write(sourceMain, mac.appending(path: "Contents/MacOS/Fixture"))
        try write(PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Fixture"], format: .xml, options: 0), mac.appending(path: "Contents/Info.plist"))
        let basePackage = Data([0x44, 0x42, 0x50, 0x46, 2, 0, 0, 0, 1, 0, 0, 0] + Array(repeating: 0x41, count: 100))
        let script = Data("synthetic gameplay archive bytes".utf8)
        try write(basePackage, mac.appending(path: "Contents/Data/Client/base.package"))
        try write(script, mac.appending(path: "Contents/Data/Simulation/Gameplay/test.zip"))
        var manifestPacks: [[String: Any]] = []
        for (index, id) in ["EP01", "SP01"].enumerated() {
            let fullVersion = ["packversion": "1.0.0.0", "assetsversion": "42"]
            let deltaVersion = ["packversion": "1.129.39.1230", "assetsversion": "43", "baseassetsversion": "42"]
            let full = try makePack(root: packs.appending(path: id), version: fullVersion, delta: false, value: UInt8(index + 1))
            let delta = try makePack(root: mac.appending(path: "Contents/Delta/\(id)"), version: deltaVersion, delta: true, value: UInt8(index + 3))
            manifestPacks.append(["id": id, "enum": index + 1, "full": full, "delta": delta])
        }
        // Finder metadata is ignored for validation and never copied into output.
        try write(Data("metadata".utf8), packs.appending(path: "EP01/.DS_Store"))
        let manifest: [String: Any] = ["schema_version": 1, "content_only": true,
            "base_game_version": "1.129.39.1230", "base_default_ini_sha256": digest(defaultINI), "packs": manifestPacks]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try write(manifestData, profile.appending(path: "SimsPackManifest.json"))
        let runtime = root.appending(path: "template/Payload/TheSims4.app")
        try write(defaultINI, runtime.appending(path: "GameData/Resources/Default.ini"))
        try write(manifestData, runtime.appending(path: "GameData/SimsPackManifest.json"))
        let info: [String: Any] = ["CFBundleExecutable": "Fixture", "CFBundleIdentifier": "com.ea.sims4.ipadport",
            "CFBundleName": "The Sims 4", "CFBundleShortVersionString": "1.31", "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "PortToIosBundledContent": true, "PortToIosDynamicPacks": true,
            "SimsLocalProfileSeed": true]
        try write(PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0), runtime.appending(path: "Info.plist"))
        let cSource = root.appending(path: "fixture.c")
        try write(Data("int main(void) { return 0; }\n".utf8), cSource)
        let sdk = try run("/usr/bin/xcrun", ["--sdk", "iphoneos", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try run("/usr/bin/xcrun", ["--sdk", "iphoneos", "clang", "-target", "arm64-apple-ios14.0", "-isysroot", sdk,
                                      "-nostdlib", "-lSystem", "-Wl,-e,_main", cSource.path, "-o", runtime.appending(path: "Fixture").path])
        _ = try run("/usr/bin/codesign", ["--force", "--sign", "-", runtime.appending(path: "Fixture").path])
        _ = try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", "--norsrc", "--noextattr", runtime.deletingLastPathComponent().path, profile.appending(path: "runtime.zip").path])
        let runtimeSize = try enumerate(runtime).filter(\.regular).reduce(Int64(0)) { $0 + Int64($1.bytes) }
        let dataFiles = [record("Client/base.package", basePackage, header: true), record("Simulation/Gameplay/test.zip", script)]
        let metadata: [String: Any] = ["schema": 1, "supportedGameVersion": "1.129.39.1230", "runtimeVersion": "1.31",
            "defaultINIHash": digest(defaultINI), "macExecutableSHA256": [digest(sourceMain)],
            "nativePackIDs": ["EP01": 1, "SP01": 2, "EP02": 3, "GP01": 4],
            "runtimeArchiveSHA256": digest(try Data(contentsOf: profile.appending(path: "runtime.zip"))),
            "manifestSHA256": digest(manifestData), "runtimeUncompressedBytes": runtimeSize, "baseDataFiles": dataFiles]
        try write(JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys]), profile.appending(path: "profile.json"))
    }

    func makePack(root: URL, version: [String: String], delta: Bool, value: UInt8, structural: Bool = false) throws -> [String: Any] {
        let ini = Data(("[Version]\n" + version.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n") + "\n").utf8)
        let cfg = Data("Priority 100\nPackedFile *.package\n".utf8)
        var dbpf = Data([0x44, 0x42, 0x50, 0x46, 2, 0, 0, 0, 1, 0, 0, 0] + Array(repeating: value, count: 100))
        if structural {
            dbpf = Data(repeating: 0, count: 120)
            dbpf.replaceSubrange(0..<12, with: [0x44, 0x42, 0x50, 0x46, 2, 0, 0, 0, 1, 0, 0, 0])
            dbpf[36] = 1 // One bounded index record.
            dbpf[44] = 24
            dbpf[60] = 3
            dbpf[64] = 96
        }
        let kind = delta ? "Delta" : "Full"
        let files: [(String, Data, Bool)] = [("Version.ini", ini, false), ("ResourceClient.cfg", cfg, false),
            ("ResourceSimulation.cfg", cfg, false), ("Client\(kind)Build0.package", dbpf, true), ("Simulation\(kind)Build0.package", dbpf, true)]
        for (name, data, _) in files { try write(data, root.appending(path: name)) }
        return ["version": version, "files": files.map { record($0.0, $0.1, header: $0.2) }]
    }

    func addDynamicPair(id: String, baseVersion: String = "1.129.39.1230") throws -> (full: [String: Any], delta: [String: Any]) {
        let fullAssets = "1.assets.future_branch-2-\(id.lowercased()).42"
        let deltaAssets = "1.assets.future_branch-2-\(id.lowercased()).43"
        let full = try makePack(root: packs.appending(path: id), version: ["packversion": "5.0.170.1020", "assetsversion": fullAssets],
                                delta: false, value: 1, structural: true)
        let delta = try makePack(root: mac.appending(path: "Contents/Delta/\(id)"),
                                 version: ["packversion": baseVersion, "assetsversion": deltaAssets, "baseassetsversion": fullAssets],
                                 delta: true, value: 2, structural: true)
        return (full, delta)
    }

    func addDeltaOnlyManifest(id: String, nativeEnum: Int, delta: [String: Any]) throws {
        let manifestURL = profile.appending(path: "SimsPackManifest.json")
        var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
        var entries = manifest["packs"] as! [[String: Any]]
        entries.append(["id": id, "enum": nativeEnum, "full": NSNull(), "delta": delta])
        manifest["packs"] = entries
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: manifestURL)
        try refreshProfile()
    }

    func refreshProfile() throws {
        let runtime = root.appending(path: "template/Payload/TheSims4.app")
        let manifest = try Data(contentsOf: profile.appending(path: "SimsPackManifest.json"))
        try manifest.write(to: runtime.appending(path: "GameData/SimsPackManifest.json"))
        let archive = profile.appending(path: "runtime.zip")
        try FileManager.default.removeItem(at: archive)
        _ = try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", "--norsrc", "--noextattr", runtime.deletingLastPathComponent().path, archive.path])
        let metadataURL = profile.appending(path: "profile.json")
        var metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)) as! [String: Any]
        metadata["manifestSHA256"] = digest(manifest)
        metadata["runtimeArchiveSHA256"] = digest(try Data(contentsOf: archive))
        metadata["runtimeUncompressedBytes"] = try enumerate(runtime).filter(\.regular).reduce(Int64(0)) { $0 + Int64($1.bytes) }
        try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys]).write(to: metadataURL)
    }

    func record(_ path: String, _ data: Data, header: Bool = false) -> [String: Any] {
        var result: [String: Any] = ["path": path, "bytes": data.count]
        if header { result["header12"] = data.prefix(12).map { String(format: "%02x", $0) }.joined() }
        else { result["sha256"] = digest(data) }
        return result
    }

    func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    func snapshot(_ directory: URL) throws -> [String: String] {
        let canonical = directory.standardizedFileURL.resolvingSymlinksInPath()
        return try Dictionary(uniqueKeysWithValues: enumerate(canonical).filter(\.regular).map {
            (String($0.url.path.dropFirst(canonical.path.count + 1)), digest(try Data(contentsOf: $0.url)))
        })
    }

    func unpack(_ archive: URL, name: String) throws -> URL {
        let target = root.appending(path: "unpacked-\(name)")
        _ = try run("/usr/bin/unzip", ["-qq", archive.path, "-d", target.path])
        return target.appending(path: "Payload/TheSims4.app")
    }

    func info(_ app: URL) throws -> [String: Any] {
        try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appending(path: "Info.plist")), format: nil) as! [String: Any]
    }

    func stageDirectories() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".porttoios-") }
    }

    func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: output, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw PortError.command(text) }
        return text
    }
}

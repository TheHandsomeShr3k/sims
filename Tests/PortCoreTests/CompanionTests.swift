import Foundation
import Testing
@testable import PortCore

@Suite("Save protection and companion settings")
struct CompanionTests {
    final class Fixture {
        let root: URL
        var saves: URL { root.appendingPathComponent("saves") }
        var backups: URL { root.appendingPathComponent("backups") }
        init() throws {
            // /tmp and /var are system symlinks on macOS; use the actual path.
            let pointer = realpath(FileManager.default.temporaryDirectory.path, nil)!
            let path = String(cString: pointer); free(pointer)
            root = URL(fileURLWithPath: path).appendingPathComponent("companion-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: saves, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        func write(_ value: String, _ path: String = "Slot_00000001.save") throws {
            try Data(value.utf8).write(to: saves.appendingPathComponent(path))
        }
    }
    private func makeSUT() throws -> Fixture { try Fixture() }

    @Test func restorePreservesPriorSavesAndRestoresExactSnapshot() throws {
        let f = try makeSUT(); try f.write("original")
        let snapshot = try SaveLibrary.backup(f.saves, in: f.backups, reason: "test")
        try f.write("new progress"); try f.write("second household", "Slot_00000002.save")
        let before = try SaveLibrary.inventory(f.saves)
        try SaveLibrary.restore(from: f.backups.appendingPathComponent(snapshot.id.uuidString + "/saves"), records: snapshot.records, to: f.saves, backups: f.backups, expected: before)
        #expect(SaveLibrary.sameContent(try SaveLibrary.inventory(f.saves), snapshot.records))
        let backups = try SaveLibrary.snapshots(in: f.backups)
        #expect(backups.count == 2)
        #expect(backups.contains { SaveLibrary.sameContent($0.records, before) })
    }
    @Test func stalePreviewCannotOverwriteNewProgress() throws {
        let f = try makeSUT(); try f.write("old")
        let snapshot = try SaveLibrary.backup(f.saves, in: f.backups, reason: "test")
        try f.write("new")
        #expect(throws: PortError.self) {
            try SaveLibrary.restore(from: f.backups.appendingPathComponent(snapshot.id.uuidString + "/saves"), records: snapshot.records, to: f.saves, backups: f.backups, expected: snapshot.records)
        }
        #expect(try String(contentsOf: f.saves.appendingPathComponent("Slot_00000001.save"), encoding: .utf8) == "new")
    }
    @Test func corruptBackupCannotReplaceSaves() throws {
        let f = try makeSUT(); try f.write("original")
        let snapshot = try SaveLibrary.backup(f.saves, in: f.backups, reason: "test")
        let source = f.backups.appendingPathComponent(snapshot.id.uuidString + "/saves")
        try Data("corrupted".utf8).write(to: source.appendingPathComponent("Slot_00000001.save"))
        #expect(throws: PortError.self) { try SaveLibrary.restore(from: source, records: snapshot.records, to: f.saves, backups: f.backups, expected: snapshot.records) }
        #expect(SaveLibrary.sameContent(try SaveLibrary.inventory(f.saves), snapshot.records))
    }
    @Test func linksAndEscapingPathsAreRejected() throws {
        let f = try makeSUT()
        try FileManager.default.createSymbolicLink(at: f.saves.appendingPathComponent("Slot_00000001.save"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        #expect(throws: PortError.self) { try SaveLibrary.inventory(f.saves) }
        for path in ["../saves", "/saves", "a//b", "a/../b", "a\\b", ""] { #expect(!SaveLibrary.validPath(path)) }
    }
    @Test func missingSaveFolderProducesExplicitEmptyBackup() throws {
        let f = try makeSUT()
        let snapshot = try SaveLibrary.backup(f.root.appendingPathComponent("missing"), in: f.backups, reason: "empty")
        #expect(snapshot.records.isEmpty)
        #expect(try SaveLibrary.snapshots(in: f.backups).count == 1)
    }
    @Test func protectedOrChangedArtifactsCannotBeDeleted() throws {
        let f = try makeSUT(); try f.write("keep")
        let file = f.saves.appendingPathComponent("Slot_00000001.save")
        let artifact = try CompanionStorage.artifact(file, kind: "test")
        #expect(throws: PortError.self) { try CompanionStorage.remove([artifact], protected: [f.saves], volume: f.root) }
        try f.write("changed and longer")
        #expect(throws: PortError.self) { try CompanionStorage.remove([artifact], protected: [], volume: f.root) }
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
    @Test func cleanupReportsMeasuredFreeSpaceAndOnlyDeletesSelection() throws {
        let f = try makeSUT(); try f.write("disposable"); try f.write("keep", "Slot_00000002.save")
        let artifact = try CompanionStorage.artifact(f.saves.appendingPathComponent("Slot_00000001.save"), kind: "test")
        let receipt = try CompanionStorage.remove([artifact], protected: [], volume: f.root)
        #expect(receipt.freeBytesBefore > 0 && receipt.freeBytesAfter > 0)
        #expect(try SaveLibrary.inventory(f.saves).map(\.path) == ["Slot_00000002.save"])
    }
    @Test func settingsRejectInvalidNumbersAndRoundTripDeviceContract() throws {
        var prefs = CompanionPreferences(); prefs.padSize = 1.1; prefs.rightClick = false
        let data = try prefs.data()
        #expect(try JSONDecoder().decode(CompanionPreferences.self, from: data) == prefs)
        prefs.sensitivity = .infinity
        #expect(throws: PortError.self) { try prefs.validate() }
        prefs.sensitivity = 1; prefs.phoneSize = 0.1
        #expect(throws: PortError.self) { try prefs.validate() }
    }
    @Test func deviceListExcludesSimulatorsAndRetainsDisconnectedDevices() throws {
        let data = Data(#"{"info":{"outcome":"success"},"result":{"devices":[{"identifier":"real","properties":{"hardware":{"deviceType":"iPhone"},"state":{"name":"Phone"},"connection":{"state":"connected"}}},{"identifier":"sim","properties":{"hardware":{"deviceType":"iPad","reality":"simulated"}}},{"identifier":"away","hardwareProperties":{"deviceType":"iPad"},"deviceProperties":{"name":"Pad"},"connectionProperties":{"tunnelState":"unavailable"}}]}}"#.utf8)
        let devices = try CompanionDeviceClient.parseDevices(data)
        #expect(devices.map(\.id) == ["real", "away"])
        #expect(devices[0].connected && !devices[1].connected)
    }
}

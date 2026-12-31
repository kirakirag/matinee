import Foundation
import Testing
@testable import MatineeKit

struct SyncExportTests {
    @Test func standaloneCopyInWALModeNeedsNoSidecars() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appending(path: "library.sqlite")
        let standalone = dir.appending(path: "copy ?#.sqlite")
        let output = dir.appending(path: "library.matinee")
        try Store(path: source).upsert([HistoryEntry.sample(i: 1)])
        do {
            let db = try SQLite(path: source.path)
            try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        try FileManager.default.copyItem(at: source, to: standalone)
        let snapshot = try Store.exportSync(from: standalone, to: output, deviceName: "Test")
        #expect(snapshot.history.first?.videoId == HistoryEntry.sample(i: 1).id)
        #expect(!FileManager.default.fileExists(atPath: standalone.path + "-wal"))
    }

    @Test func exportRejectsMissingFilesDatabaseAliasesAndSQLiteSidecars() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "library.sqlite")
        let output = directory.appending(path: "copy.matinee")
        #expect(throws: (any Error).self) { try Store.exportSync(from: url, to: output, deviceName: "Test") }
        #expect(!FileManager.default.fileExists(atPath: url.path))

        try Store(path: url).upsert([HistoryEntry.sample(i: 1)])
        let original = try Data(contentsOf: url)
        let link = directory.appending(path: "alias.matinee")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        try FileManager.default.linkItem(at: url, to: output)
        for target in [url, link, output] + ["-wal", "-shm", "-journal"].map({ URL(filePath: url.path + $0) }) {
            #expect(throws: DatabaseError.self) { try Store.exportSync(from: url, to: target, deviceName: "Test") }
            #expect(try Data(contentsOf: url) == original)
        }
    }

    @Test func exportIncludesUncheckpointedRowsAndLeavesAnOlderDatabaseUnchanged() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appending(path: "library.sqlite")
        let output = dir.appending(path: "library.matinee")
        try Store(path: source).upsert([HistoryEntry.sample(i: 1)])
        let db = try SQLite(path: source.path)
        try db.execute("ALTER TABLE history DROP COLUMN restored_at")
        try db.execute("UPDATE history SET position = 34")
        try db.execute("ALTER TABLE download DROP COLUMN sound_only")
        try db.execute("PRAGMA user_version = 14")
        let original = try Data(contentsOf: source)
        let result = try Store.exportSync(from: source, to: output, deviceName: "Mac")
        #expect(result.sourceDeviceName == "Mac")
        #expect(result.history.first?.positionSeconds == 34)
        #expect(try SyncSnapshot.loadValidated(from: output) == result)
        #expect(try Data(contentsOf: source) == original)
        #expect(try db.query("PRAGMA user_version") { $0.int(0) }.first == 14)
    }

    @Test func invalidSnapshotDoesNotReplaceAnEarlierExport() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appending(path: "library.sqlite")
        let output = dir.appending(path: "library.matinee")
        let store = try Store(path: source)
        let valid = try Store.exportSync(from: source, to: output, deviceName: "Mac")
        try store.upsert([HistoryEntry.sample(i: 1, title: String(repeating: "x", count: 1001))])
        #expect(throws: SyncFormatError.invalidFile) { try Store.exportSync(from: source, to: output, deviceName: "Mac") }
        #expect(try SyncSnapshot.loadValidated(from: output) == valid)
    }
}

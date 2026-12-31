import Foundation
import Testing
@testable import MatineeKit

struct SyncStoreTests {
    @Test func migratesAnUndoFromVersion14WithoutChangingWatchDates() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "matinee.sqlite")
        let entry = HistoryEntry.sample(i: 1)
        let deletion = entry.watchedAt.timeIntervalSince1970 + 500
        do {
            let store = try Store(path: url)
            try store.upsert([entry, .sample(i: 2)])
            try store.deleteHistory(videoId: "gone")
        }
        do {
            let db = try SQLite(path: url.path)
            try db.execute("ALTER TABLE history DROP COLUMN restored_at")
            try db.execute("ALTER TABLE download DROP COLUMN sound_only")
            try db.execute("DROP INDEX imported_watched")
            try db.execute("INSERT INTO channel VALUES ('UC1', 'Restored', NULL, 100)")
            try db.execute("INSERT INTO sync_tombstone VALUES ('channel', 'UC1', 150)")
            try db.execute("INSERT INTO dismissal VALUES ('v', 'Hidden', NULL, 0, 100)")
            try db.execute("INSERT INTO sync_tombstone VALUES ('dismissal', 'v', 150)")
            try db.execute("INSERT INTO sync_tombstone VALUES ('history', ?, ?)", [.text(entry.id), .real(deletion)])
            try db.execute("PRAGMA user_version = 14")
        }
        let upgraded = try Store(path: url)
        let snapshot = try upgraded.syncSnapshot()
        #expect(snapshot.tombstones.map(\.itemId) == ["gone"])
        #expect(try #require(snapshot.channels.first?.subscribedAt) > 150)
        #expect(try #require(snapshot.dismissals.first?.at) > 150)
        #expect(try upgraded.history() == [.sample(i: 2), entry])
        #expect(try #require(snapshot.history.first?.restoredAt) > deletion)
        #expect(snapshot.history.last?.restoredAt == nil)
        let reopened = try Store(path: url)
        #expect(try reopened.syncSnapshot().history == snapshot.history)
    }

    @Test func failedMigrationRollsBackItsChangesAndVersion() throws {
        let db = try SQLite(path: ":memory:")
        try db.execute("PRAGMA user_version = 14")
        // The ALTER succeeds, then the index creation fails because imported_watch is missing.
        try db.execute("CREATE TABLE history(video_id TEXT PRIMARY KEY)")
        #expect(throws: SQLiteError.self) { try Store.migrate(db) }
        #expect(try db.query("PRAGMA user_version") { $0.int(0)! } == [14])
        #expect(try db.query("PRAGMA table_info(history)") { $0.text(1)! } == ["video_id"])
    }

    @Test func failedMergeRollsBackEveryTable() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "matinee.sqlite")
        let store = try Store(path: url)
        try store.upsert([HistoryEntry.sample(i: 1)])
        let db = try SQLite(path: url.path)
        try db.execute("""
            CREATE TRIGGER prevent_deletion BEFORE INSERT ON sync_tombstone
            BEGIN SELECT RAISE(ABORT, 'failed to save deletion'); END
            """)
        let before = try store.syncSnapshot(exportedAt: .distantPast)
        let incoming = SyncSnapshot(
            channels: [SyncChannel(id: "UC1", name: "First", thumbnailURL: nil, subscribedAt: 1)],
            tombstones: [SyncTombstone(kind: .history, itemId: HistoryEntry.sample(i: 1).id, deletedAt: 2_000_000_000)]
        )
        #expect(throws: SQLiteError.self) { try store.mergeSync(with: incoming) }
        #expect(try store.syncSnapshot(exportedAt: .distantPast) == before)
    }

    @Test func concurrentMergesKeepEveryDevicesChanges() async throws {
        let store = try Store.inMemory()
        try store.upsert((1...100).map { HistoryEntry.sample(i: $0) })
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 1...8 {
                group.addTask {
                    let channel = SyncChannel(id: "UC\(i)", name: "Channel \(i)", thumbnailURL: nil, subscribedAt: 1)
                    try store.mergeSync(with: SyncSnapshot(channels: [channel]))
                }
            }
            try await group.waitForAll()
        }
        #expect(try store.subscriptions().count == 8)
        #expect(try store.history().count == 100)
    }

    @Test func changingOneChannelDoesNotRewriteHistory() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "matinee.sqlite")
        let store = try Store(path: url)
        try store.upsert([HistoryEntry.sample(i: 1)])
        let db = try SQLite(path: url.path)
        for operation in ["INSERT", "UPDATE", "DELETE"] {
            try db.execute("""
                CREATE TRIGGER prevent_\(operation) BEFORE \(operation) ON history
                BEGIN SELECT RAISE(ABORT, 'unexpected history write'); END
                """)
        }
        let channel = SyncChannel(id: "UC1", name: "First", thumbnailURL: nil, subscribedAt: 1)
        let result = try store.mergeSync(with: SyncSnapshot(channels: [channel]))
        #expect(result.changes == SyncChangeSummary(channels: 1))
        #expect(try store.history() == [.sample(i: 1)])
        #expect(try store.mergeSync(with: result.snapshot).changes.isEmpty)
    }

    @Test func undoSurvivesSyncEvenWhenTheDeletionAlreadyReachedAnotherDevice() throws {
        let store = try Store.inMemory(), peer = try Store.inMemory()
        let entry = HistoryEntry.sample(i: 1)
        try store.upsert([entry, .sample(i: 2)])
        try peer.mergeSync(with: store.syncSnapshot())
        try store.deleteHistory(videoId: entry.id)
        let deleted = try peer.mergeSync(with: store.syncSnapshot()).snapshot
        #expect(try peer.history() == [.sample(i: 2)])

        try store.upsert([entry])
        #expect(try store.tombstones().isEmpty)
        let restored = try store.mergeSync(with: deleted).snapshot
        try peer.mergeSync(with: SyncSnapshot.decode(restored.encode()))
        #expect(try peer.history() == [.sample(i: 2), entry])
        #expect(try peer.tombstones().isEmpty)
        #expect(try store.mergeSync(with: peer.syncSnapshot()).changes.isEmpty)
        try peer.deleteHistory(videoId: entry.id)
        try store.mergeSync(with: peer.syncSnapshot())
        #expect(try store.history() == [.sample(i: 2)])
    }

    @Test func historyMetadataTiesResolveTheSameOnBothDevices() {
        let first = SyncHistoryEntry(videoId: "v", title: "Video", channelId: nil, channelName: "Channel",
                                     lengthSeconds: 30, publishedAt: 1, watchedAt: 5, positionSeconds: 10)
        var second = first
        second.lengthSeconds = 31
        second.publishedAt = 2
        let a = SyncSnapshot(history: [first]), b = SyncSnapshot(history: [second])
        #expect(SyncMerge.merge(a, b) == SyncMerge.merge(b, a))
        var restored = first
        restored.restoredAt = restored.watchedAt
        let c = SyncSnapshot(history: [restored])
        #expect(SyncMerge.merge(a, c) == SyncMerge.merge(c, a))
    }

    @Test func hidingAgainAfterUndoWinsEvenWhenADeviceClockIsBehind() throws {
        let store = try Store.inMemory()
        let dismissal = Dismissal(videoId: "v", title: "Video", channelId: nil, hidesChannel: false,
                                  at: Date(timeIntervalSince1970: 10))
        try store.dismiss(dismissal)
        try store.undoDismissal(videoId: "v", at: Date(timeIntervalSince1970: 20))
        let undone = try store.syncSnapshot()
        try store.dismiss(dismissal)
        try store.mergeSync(with: undone)
        #expect(try store.dismissals().map(\.videoId) == ["v"])
        #expect(try store.tombstones().isEmpty)
    }

    @Test func legacyAuthorTiesResolveTheSameOnBothDevices() throws {
        let a = SyncDismissal(videoId: "v", title: "Video", channelId: nil, hidesChannel: false, at: 1)
        var b = a
        b.channelId = ""
        let local = SyncSnapshot(dismissals: [a]), remote = SyncSnapshot(dismissals: [b])
        #expect(try SyncSnapshot.decode(remote.encode()).dismissals == [b])
        #expect(SyncMerge.merge(local, remote) == SyncMerge.merge(remote, local))
    }

    @Test func previewDistinguishesRealRemovalsFromOtherDevicesDeletionRecords() throws {
        let store = try Store.inMemory()
        let entry = HistoryEntry.sample(i: 1)
        try store.upsert([entry])
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).matinee")
        defer { try? FileManager.default.removeItem(at: file) }
        let incoming = SyncSnapshot(tombstones: [
            SyncTombstone(kind: .history, itemId: entry.id, deletedAt: entry.watchedAt.timeIntervalSince1970 + 1),
            SyncTombstone(kind: .channel, itemId: "UC2", deletedAt: 300)
        ])
        try incoming.encode().write(to: file)
        let preview = try SyncImportPreview.load(from: file, store: store)
        #expect(preview.changes.removals == 1)
        #expect(preview.confirmationMessage.contains("remove 1 item from this device"))
        #expect(try store.history() == [entry])
    }

    @Test func legacyAuthorMetadataDoesNotBlockTheWholeLibrary() throws {
        let entries = ["", "@test.channel"].enumerated().map { index, author in
            SyncHistoryEntry(videoId: "video\(index)", title: "Video", channelId: author, channelName: "Channel",
                             lengthSeconds: nil, publishedAt: nil, watchedAt: 1, positionSeconds: 0)
        }
        let data = try SyncSnapshot(history: entries).encode()
        #expect(try SyncSnapshot.decode(data).history == entries)
    }

    @Test func networkSnapshotsUseTheSameValidationAsFiles() throws {
        let unsupported = SyncSnapshot(version: 42)
        let invalid = SyncSnapshot(history: [
            SyncHistoryEntry(videoId: "v", title: "Video", channelId: nil, channelName: "Chan",
                             lengthSeconds: 100, publishedAt: nil, watchedAt: 10, positionSeconds: -1)
        ])
        for snapshot in [unsupported, invalid] {
            let request = SyncMessage.sync(deviceId: "a", deviceName: "Phone", snapshot: snapshot)
            let reply = SyncMessage.syncResult(deviceId: "b", deviceName: "Mac", snapshot: snapshot)
            for message in [request, reply] {
                let payload = try JSONEncoder().encode(message)
                #expect(throws: SyncFormatError.self) { try SyncMessage.decodePayload(payload) }
            }
        }
    }
}

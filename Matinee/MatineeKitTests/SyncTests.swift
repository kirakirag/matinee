import CryptoKit
import Foundation
import Network
import Synchronization
import Testing
@testable import MatineeKit

@Suite struct SyncTests {
    @Test func cancelledPairingDoesNotWaitForAnUnresponsiveAddress() async throws {
        let queue = DispatchQueue(label: "matinee.tests.silent-peer")
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        let accepted = Mutex<NWConnection?>(nil)
        listener.newConnectionHandler = { connection in
            accepted.withLock { $0 = connection }
            connection.start(queue: queue)
        }
        listener.start(queue: queue)
        defer {
            listener.cancel()
            accepted.withLock { $0?.cancel() }
        }
        let port = try await waitFor { listener.port.flatMap { $0 == .any ? nil : $0.rawValue } }
        let engine = SyncEngine(store: try Store.inMemory(), peerStore: MemoryPeerStore(id: "a", name: "Phone"),
                                enableBonjour: false)
        let attempt = Task { try await engine.pair(host: "127.0.0.1", pairingPort: port, code: "123456") }
        defer { attempt.cancel() }
        _ = try await waitFor { accepted.withLock { $0 } }
        let start = ContinuousClock.now
        attempt.cancel()
        await #expect(throws: CancellationError.self) { try await attempt.value }
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(engine.currentState().pairedDevices.isEmpty)
    }

    @Test func previewDoesNotWriteAndConfirmationPreservesChangesMadeWhileOpen() throws {
        let store = try Store.inMemory()
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).matinee")
        defer { try? FileManager.default.removeItem(at: file) }
        let channel = SyncChannel(id: "UC1", name: "First", thumbnailURL: nil, subscribedAt: 1)
        let incoming = SyncSnapshot(sourceDeviceName: "Phone", channels: [channel])
        try incoming.encode().write(to: file)
        let preview = try SyncImportPreview.load(from: file, store: store)
        #expect(preview.confirmationMessage == "From Phone. Will merge 1 channel.")
        #expect(try store.subscriptions().isEmpty)
        try store.upsert([HistoryEntry.sample(i: 1)])
        try store.mergeSync(with: preview.snapshot)
        #expect(try store.subscriptions().map(\.id) == ["UC1"])
        #expect(try store.history() == [.sample(i: 1)])
        #expect(try SyncImportPreview.load(from: file, store: store).changes.isEmpty)
    }

    @Test func wireFormatRoundTripAndVersionCheck() throws {
        let snap = SyncSnapshot(
            exportedAt: 1000.25,
            history: [SyncHistoryEntry(videoId: "abc", title: "Title", channelId: "UC1", channelName: "Chan",
                                       lengthSeconds: 120, publishedAt: 900, watchedAt: 999.5, positionSeconds: 42.5)],
            channels: [SyncChannel(id: "UC1", name: "Chan", thumbnailURL: "https://example.com/a.png", subscribedAt: 500)],
            dismissals: [SyncDismissal(videoId: "bad", title: "Skip", channelId: "UC2", hidesChannel: true, at: 800)],
            playlists: [SyncPlaylist(id: "PL1", title: "List", channelName: "Chan", videoCount: 10, openedAt: 700)],
            tombstones: [SyncTombstone(kind: .history, itemId: "old", deletedAt: 950)]
        )
        let data = try snap.encode()
        let decoded = try SyncSnapshot.decode(data)
        #expect(decoded == snap)

        let bad = try SyncSnapshot(version: 99, exportedAt: 1).encode()
        #expect(throws: SyncFormatError.unsupportedVersion(99)) {
            _ = try SyncSnapshot.decode(bad)
        }
    }

    @Test func mergeIsCommutativeAssociativeAndIdempotent() {
        let a = SyncSnapshot(
            exportedAt: 100,
            history: [
                SyncHistoryEntry(videoId: "v1", title: "A", channelId: nil, channelName: "C",
                                 lengthSeconds: 300, publishedAt: nil, watchedAt: 10, positionSeconds: 20),
                SyncHistoryEntry(videoId: "v2", title: "SameTs", channelId: "UCa", channelName: "C1",
                                 lengthSeconds: nil, publishedAt: 5, watchedAt: 50, positionSeconds: 15),
            ],
            channels: [SyncChannel(id: "UC1", name: "Old", thumbnailURL: nil, subscribedAt: 10)],
            dismissals: [SyncDismissal(videoId: "d1", title: "D", channelId: "UC9", hidesChannel: false, at: 40)],
            playlists: [SyncPlaylist(id: "PL1", title: "P", channelName: nil, videoCount: 5, openedAt: 20)],
            tombstones: [SyncTombstone(kind: .channel, itemId: "UC2", deletedAt: 30)]
        )
        let b = SyncSnapshot(
            exportedAt: 200,
            history: [
                SyncHistoryEntry(videoId: "v1", title: "B", channelId: "UC1", channelName: "C",
                                 lengthSeconds: nil, publishedAt: 2, watchedAt: 25, positionSeconds: 99),
                SyncHistoryEntry(videoId: "v2", title: "SameTs", channelId: "UCb", channelName: "C2",
                                 lengthSeconds: 400, publishedAt: nil, watchedAt: 50, positionSeconds: 80),
            ],
            channels: [
                SyncChannel(id: "UC1", name: "New", thumbnailURL: "https://example.com/1.png", subscribedAt: 20),
                SyncChannel(id: "UC2", name: "Deleted", thumbnailURL: nil, subscribedAt: 25),
            ],
            dismissals: [SyncDismissal(videoId: "d1", title: "D", channelId: "UC9", hidesChannel: true, at: 40)],
            playlists: [SyncPlaylist(id: "PL1", title: "P2", channelName: "Chan", videoCount: nil, openedAt: 30)],
            tombstones: [SyncTombstone(kind: .playlist, itemId: "PL2", deletedAt: 15)]
        )
        let c = SyncSnapshot(
            exportedAt: 300,
            history: [SyncHistoryEntry(videoId: "v1", title: "C", channelId: "UC1", channelName: "C",
                                       lengthSeconds: 300, publishedAt: 2, watchedAt: 15, positionSeconds: 50)],
            channels: [SyncChannel(id: "UC2", name: "Resubscribed", thumbnailURL: nil, subscribedAt: 40)],
            playlists: [SyncPlaylist(id: "PL2", title: "OldList", channelName: nil, videoCount: 2, openedAt: 10)]
        )

        let ab = SyncMerge.merge(a, b)
        let ba = SyncMerge.merge(b, a)
        #expect(ab == ba)
        #expect(SyncMerge.merge(ab, ab) == ab)
        #expect(SyncMerge.merge(ab, b) == ab)
        #expect(SyncMerge.merge(SyncMerge.merge(a, b), c) == SyncMerge.merge(a, SyncMerge.merge(b, c)))

        // Check conflict winners & nil fallbacks.
        let v1 = ab.history.first { $0.videoId == "v1" }!
        #expect(v1.positionSeconds == 99)
        #expect(v1.lengthSeconds == 300)
        #expect(v1.channelId == "UC1")
        let d1 = ab.dismissals.first { $0.videoId == "d1" }!
        #expect(d1.hidesChannel == true)
        let p1 = ab.playlists.first { $0.id == "PL1" }!
        #expect(p1.title == "P2")
        #expect(p1.videoCount == 5)
        // Tombstone beats older subscribe in ab, but newer resubscribe in c revives UC2 and drops tombstone.
        #expect(ab.channels.contains { $0.id == "UC2" } == false)
        let abc = SyncMerge.merge(ab, c)
        #expect(abc.channels.first { $0.id == "UC2" }?.name == "Resubscribed")
        #expect(abc.tombstones.contains { $0.kind == .channel && $0.itemId == "UC2" } == false)
        // Equal timestamp tie favors tombstone deterministically.
        let tied = SyncMerge.merge(
            SyncSnapshot(channels: [SyncChannel(id: "UCx", name: "Live", thumbnailURL: nil, subscribedAt: 10)]),
            SyncSnapshot(tombstones: [SyncTombstone(kind: .channel, itemId: "UCx", deletedAt: 10)])
        )
        #expect(tied.channels.isEmpty)
        #expect(tied.tombstones.count == 1)
    }

    @Test func storeTombstonesAndClockSkew() throws {
        let store = try Store.inMemory()
        let future = Date(timeIntervalSince1970: 5_000_000_000)
        try store.upsert([HistoryEntry(videoId: "vid1", title: "Future", channelId: "UC1", channelName: "C",
                                       lengthSeconds: 100, publishedAt: nil, watchedAt: future, positionSeconds: 50)])
        // Delete with an earlier wall clock: tombstone must still beat the row being deleted.
        let earlier = Date(timeIntervalSince1970: 1_000)
        try store.deleteHistory(videoId: "vid1", at: earlier)
        let snap = try store.syncSnapshot()
        #expect(snap.history.isEmpty)
        let tomb = try #require(snap.tombstones.first { $0.kind == .history && $0.itemId == "vid1" })
        #expect(tomb.deletedAt > future.timeIntervalSince1970)

        // Re-watching strictly later clears the tombstone.
        let later = Date(timeIntervalSince1970: 5_000_000_010)
        try store.upsert([HistoryEntry(videoId: "vid1", title: "Again", channelId: "UC1", channelName: "C",
                                       lengthSeconds: 100, publishedAt: nil, watchedAt: later, positionSeconds: 12)])
        let snap2 = try store.syncSnapshot()
        #expect(snap2.history.count == 1)
        #expect(snap2.tombstones.isEmpty)
    }

    @Test func migratesV13DatabasePreservingRows() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "matinee-v13-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "matinee.sqlite")

        let raw = try SQLite(path: url.path)
        try raw.execute("CREATE TABLE channel(id TEXT PRIMARY KEY, name TEXT NOT NULL, thumbnail TEXT, subscribed_at REAL NOT NULL)")
        try raw.execute("INSERT INTO channel VALUES ('UC1', 'Existing', NULL, 100)")
        try raw.execute("""
            CREATE TABLE history(video_id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_id TEXT,
                channel_name TEXT NOT NULL, length_seconds INTEGER, published_at REAL,
                watched_at REAL NOT NULL, position REAL NOT NULL)
            """)
        try raw.execute("INSERT INTO history VALUES ('v1', 'Watched', 'UC1', 'Existing', 200, NULL, 150, 75)")
        try raw.execute("CREATE TABLE recent_playlist(id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_name TEXT, video_count INTEGER, opened_at REAL NOT NULL)")
        try raw.execute("INSERT INTO recent_playlist VALUES ('PL1', 'Mix', 'Existing', 4, 120)")
        try raw.execute("CREATE TABLE dismissal(video_id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_id TEXT, hides_channel INTEGER NOT NULL, at REAL NOT NULL)")
        try raw.execute("INSERT INTO dismissal VALUES ('bad', 'Nope', NULL, 0, 130)")
        try raw.execute("""
            CREATE TABLE imported_watch(video_id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_id TEXT,
                                        channel_name TEXT NOT NULL, watched_at REAL NOT NULL)
            """)
        try raw.execute("INSERT INTO imported_watch VALUES ('v2', 'Takeout', NULL, 'Existing', 170)")
        try raw.execute("CREATE TABLE download(video_id TEXT PRIMARY KEY)")
        try raw.execute("PRAGMA user_version = 13")

        let store = try Store(path: url)
        #expect(try store.subscriptions().map(\.id) == ["UC1"])
        #expect(try store.history().map(\.positionSeconds) == [75])
        #expect(try store.recentPlaylists().map(\.id) == ["PL1"])
        #expect(try store.dismissals().map(\.videoId) == ["bad"])
        #expect(try store.recommendationProfile().seeds == ["v2", "v1"])
        #expect(try store.tombstones().isEmpty)
        try store.unsubscribe(channelId: "UC1")
        #expect(try store.tombstones().count == 1)
    }

    @Test func loopbackTLSPSKPairsSyncsTwiceAndRevokes() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "matinee-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeA = try Store(path: dir.appending(path: "a.sqlite"))
        let storeB = try Store(path: dir.appending(path: "b.sqlite"))
        let peersA = MemoryPeerStore(id: "dev-a", name: "Mac Test")
        let peersB = MemoryPeerStore(id: "dev-b", name: "iPhone Test")

        // Seed distinct data + conflict + deletions on both stores.
        try storeA.upsert([Channel(id: "UCa", name: "Chan A", thumbnailURL: nil, subscribedAt: Date(timeIntervalSince1970: 100))])
        try storeA.upsert([Channel(id: "UCdel", name: "Gone", thumbnailURL: nil, subscribedAt: Date(timeIntervalSince1970: 50))])
        try storeA.upsert([HistoryEntry(videoId: "vid1", title: "Vid", channelId: "UCa", channelName: "Chan A",
                                        lengthSeconds: 600, publishedAt: nil,
                                        watchedAt: Date(timeIntervalSince1970: 200), positionSeconds: 120)])
        try storeA.touchPlaylist(RecentPlaylist(id: "PL1", title: "List A", channelName: "Chan A", videoCount: 5,
                                                openedAt: Date(timeIntervalSince1970: 110)))

        try storeB.upsert([Channel(id: "UCb", name: "Chan B", thumbnailURL: nil, subscribedAt: Date(timeIntervalSince1970: 105))])
        try storeB.upsert([Channel(id: "UCdel", name: "Gone", thumbnailURL: nil, subscribedAt: Date(timeIntervalSince1970: 50))])
        try storeB.unsubscribe(channelId: "UCdel", at: Date(timeIntervalSince1970: 90))
        try storeB.upsert([HistoryEntry(videoId: "vid1", title: "Vid", channelId: "UCa", channelName: "Chan A",
                                        lengthSeconds: 600, publishedAt: nil,
                                        watchedAt: Date(timeIntervalSince1970: 260), positionSeconds: 310)])
        try storeB.dismiss(Dismissal(videoId: "d1", title: "Hide Me", channelId: "UCx", hidesChannel: true,
                                     at: Date(timeIntervalSince1970: 210)))

        let engineA = SyncEngine(store: storeA, peerStore: peersA, enableBonjour: false,
                                 preferredPort: nil, preferredPairingPort: nil)
        let engineB = SyncEngine(store: storeB, peerStore: peersB, enableBonjour: false,
                                 preferredPort: nil, preferredPairingPort: nil)
        engineA.start()
        engineB.start()
        defer { engineA.stop(); engineB.stop() }

        let code = engineA.beginPairing()
        let pairPort = try await waitFor { engineA.currentPairingPort() }

        // Wrong code must fail and yield no paired device.
        let wrongCode = code == "000000" ? "111111" : "000000"
        await #expect(throws: (any Error).self) {
            _ = try await engineB.pair(host: "127.0.0.1", pairingPort: pairPort, code: wrongCode)
        }
        #expect(peersB.loadPeers().isEmpty)
        #expect(peersA.loadPeers().isEmpty)

        // Right code pairs both sides over TLS-PSK, and both derive the same permanent 256-bit key.
        let pairedOnB = try await engineB.pair(host: "127.0.0.1", pairingPort: pairPort, code: code)
        #expect(pairedOnB.id == "dev-a")
        #expect(pairedOnB.key.count == 32)
        let syncPortA = try await waitFor { engineA.currentListeningPort() }
        #expect(pairedOnB.lastPort == syncPortA)
        let pairedOnA = try await waitFor { peersA.loadPeers().first }
        #expect(pairedOnA.id == "dev-b")
        #expect(pairedOnA.key == pairedOnB.key)

        // First sync merges both ways.
        let first = try await engineB.sync(with: "dev-a", host: "127.0.0.1", port: syncPortA)
        #expect(!first.isEmpty)

        let snapA = try storeA.syncSnapshot()
        let snapB = try storeB.syncSnapshot()
        #expect(snapA.channels == snapB.channels)
        #expect(snapA.history == snapB.history)
        #expect(snapA.dismissals == snapB.dismissals)
        #expect(snapA.playlists == snapB.playlists)
        #expect(snapA.tombstones == snapB.tombstones)
        #expect(snapA.channels.map(\.id) == ["UCa", "UCb"])
        #expect(snapA.history.first?.positionSeconds == 310)
        #expect(snapA.dismissals.map(\.videoId) == ["d1"])
        #expect(snapA.playlists.map(\.id) == ["PL1"])

        // Syncing a second time changes nothing.
        let second = try await engineB.sync(with: "dev-a", host: "127.0.0.1", port: syncPortA)
        #expect(second.isEmpty)

        // Unpairing revokes access immediately.
        engineA.unpair(deviceId: "dev-b")
        try await Task.sleep(for: .milliseconds(150))
        await #expect(throws: (any Error).self) {
            _ = try await engineB.sync(with: "dev-a", host: "127.0.0.1", port: syncPortA)
        }
    }

    @Test func pairsWithTheQRCodesSecret() async throws {
        let peersA = MemoryPeerStore(id: "dev-a", name: "Mac Test"), peersB = MemoryPeerStore(id: "dev-b", name: "iPhone Test")
        let engineA = SyncEngine(store: try Store.inMemory(), peerStore: peersA, enableBonjour: false,
                                 preferredPort: nil, preferredPairingPort: nil)
        let engineB = SyncEngine(store: try Store.inMemory(), peerStore: peersB, enableBonjour: false,
                                 preferredPort: nil, preferredPairingPort: nil)
        engineA.start()
        defer { engineA.stop() }
        _ = engineA.beginPairing()
        let port = try await waitFor { engineA.currentPairingPort() }
        await #expect(throws: (any Error).self) {
            _ = try await engineB.pair(host: "127.0.0.1", pairingPort: port, secret: SyncCrypto.generatePairingSecret())
        }
        let secret = try #require(engineA.currentState().pairingSecret)
        let pairedOnB = try await engineB.pair(host: "127.0.0.1", pairingPort: port, secret: secret)
        #expect(try await waitFor { peersA.loadPeers().first }.key == pairedOnB.key)
        #expect(engineA.currentState().pairingSecret == nil)
    }

    @Test func sharedKeyNeedsAPrivateKey() throws {
        let a = Curve25519.KeyAgreement.PrivateKey(), b = Curve25519.KeyAgreement.PrivateKey()
        let key = try #require(SyncCrypto.sharedKey(a, with: b.publicKey.rawRepresentation))
        #expect(key.count == 32)
        #expect(SyncCrypto.sharedKey(b, with: a.publicKey.rawRepresentation) == key)
        #expect(SyncCrypto.sharedKey(.init(), with: a.publicKey.rawRepresentation) != key)
        #expect(SyncCrypto.sharedKey(a, with: Data(count: 32)) == nil)   // an all-zero key would make the secret known
        #expect(SyncCrypto.sharedKey(a, with: Data([1])) == nil)
    }

    @Test func validatesSizeAndContentsBeforeMerging() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "matinee-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Oversized file is rejected before JSON parsing.
        let big = dir.appending(path: "big.matinee")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(SyncSnapshot.maxFileBytes + 1))
        try handle.close()
        #expect(throws: SyncFormatError.fileTooLarge(maxBytes: SyncSnapshot.maxFileBytes)) {
            _ = try SyncSnapshot.loadValidated(from: big)
        }

        // Invalid JSON is rejected.
        let garbage = dir.appending(path: "bad.matinee")
        try Data("not json".utf8).write(to: garbage)
        #expect(throws: SyncFormatError.invalidFile) {
            _ = try SyncSnapshot.loadValidated(from: garbage)
        }

        // Valid negative position is rejected.
        let negative = try SyncSnapshot(
            history: [SyncHistoryEntry(videoId: "abc", title: "Bad", channelId: nil, channelName: "C",
                                       lengthSeconds: 10, publishedAt: nil, watchedAt: 100, positionSeconds: -5)]
        ).encode()
        #expect(throws: SyncFormatError.invalidFile) {
            _ = try SyncSnapshot.decode(negative)
        }

        // Valid file round-trips with sourceDeviceName and builds a clear confirmation preview.
        let valid = dir.appending(path: "ok.matinee")
        let snap = SyncSnapshot(
            exportedAt: 500,
            sourceDeviceName: "MacBook Pro",
            history: [SyncHistoryEntry(videoId: "vid9", title: "Hello", channelId: "UC1", channelName: "Chan",
                                       lengthSeconds: 60, publishedAt: nil, watchedAt: 500, positionSeconds: 20)],
            channels: [SyncChannel(id: "UC1", name: "Chan", thumbnailURL: nil, subscribedAt: 400)]
        )
        try snap.encode().write(to: valid)
        let loaded = try SyncSnapshot.loadValidated(from: valid)
        #expect(loaded.sourceDeviceName == "MacBook Pro")
        let emptyLocal = SyncSnapshot(exportedAt: 100)
        let preview = SyncImportPreview(sourceDeviceName: loaded.sourceDeviceName,
                                        exportedAt: Date(timeIntervalSince1970: loaded.exportedAt),
                                        snapshot: loaded,
                                        changes: SyncMerge.diff(from: emptyLocal, to: SyncMerge.merge(emptyLocal, loaded)))
        #expect(preview.confirmationMessage == "From MacBook Pro. Will merge 1 history entry, 1 channel.")
    }

    private func waitFor<T>(_ value: () -> T?) async throws -> T {
        for _ in 0..<100 {
            if let v = value() { return v }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw SyncTransportError.timedOut
    }
}

import Foundation
import Synchronization

enum DatabaseError: LocalizedError {
    case newerSchema(Int)
    case invalidSource
    case conflictingDestination

    var errorDescription: String? {
        switch self {
        case .newerSchema(let version): "Database version \(version) requires a newer release of Matinee."
        case .invalidSource: "Choose an existing copy of a Matinee database."
        case .conflictingDestination: "Choose a separate .matinee file for the export."
        }
    }
}

/// The app's database: subscriptions and watch history. One connection, serialised by a mutex.
public final class Store: Sendable {
    private let db: Mutex<SQLite>

    public init(path: URL) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let conn = try SQLite(path: path.path)
        try Store.migrate(conn)
        db = Mutex(conn)
    }

    private init(memory: Void) throws {
        let conn = try SQLite(path: ":memory:")
        try Store.migrate(conn)
        db = Mutex(conn)
    }

    public static func inMemory() throws -> Store { try Store(memory: ()) }

    /// `<Application Support>/Matinee/matinee.sqlite` (inside the sandbox container when sandboxed).
    public static func defaultURL() -> URL {
        URL.applicationSupportDirectory.appending(path: "Matinee/matinee.sqlite")
    }

    static let schemaVersion = 15

    static func migrate(_ db: SQLite) throws {
        let version = try db.query("PRAGMA user_version") { $0.int(0) ?? 0 }.first ?? 0
        guard version <= schemaVersion else { throw DatabaseError.newerSchema(version) }
        try db.execute("PRAGMA journal_mode = WAL")
        // With WAL this can't corrupt the file; a power loss may only drop the last commits (a history position, a
        // cache row). FULL syncs on every commit: once per channel on a feed refresh, per DeArrow prefix, and on the
        // main thread for each history save during playback.
        try db.execute("PRAGMA synchronous = NORMAL")
        guard version < schemaVersion else { return }

        // Each upgrade and its version stamp commit together, so an interrupted upgrade can resume.
        func upgrade(to target: Int, _ script: String) throws {
            guard version < target else { return }
            try db.transaction {
                try db.executeScript(script + "\nPRAGMA user_version = \(target);")
            }
        }

        try upgrade(to: 1, """
            CREATE TABLE channel(id TEXT PRIMARY KEY, name TEXT NOT NULL, thumbnail TEXT, subscribed_at REAL NOT NULL);
            CREATE TABLE history(video_id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_id TEXT,
                channel_name TEXT NOT NULL, length_seconds INTEGER, published_at REAL,
                watched_at REAL NOT NULL, position REAL NOT NULL);
            CREATE INDEX history_watched ON history(watched_at DESC);
            """)
        try upgrade(to: 2, """
            CREATE TABLE feed_video(video_id TEXT PRIMARY KEY, channel_id TEXT NOT NULL, channel_name TEXT NOT NULL,
                title TEXT NOT NULL, published_at REAL NOT NULL, views INTEGER, fetched_at REAL NOT NULL);
            CREATE INDEX feed_published ON feed_video(published_at DESC);
            CREATE TABLE dearrow(video_id TEXT PRIMARY KEY, title TEXT, thumb_time REAL, fetched_at REAL NOT NULL);
            """)
        try upgrade(to: 3, """
            CREATE TABLE recent_playlist(id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_name TEXT,
                video_count INTEGER, opened_at REAL NOT NULL);
            """)
        try upgrade(to: 4, "CREATE TABLE sponsor_segments(video_id TEXT PRIMARY KEY, json TEXT NOT NULL, fetched_at REAL NOT NULL);")
        try upgrade(to: 5, """
            CREATE TABLE download(video_id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_name TEXT NOT NULL,
                channel_id TEXT, length_seconds INTEGER, state TEXT NOT NULL, error TEXT, bytes INTEGER,
                added_at REAL NOT NULL);
            """)
        // replaceFeed deletes by channel once per channel per refresh; without this each delete scans the table.
        try upgrade(to: 6, "CREATE INDEX IF NOT EXISTS feed_channel ON feed_video(channel_id);")
        // max_height 0 is "best". Rows are dropped once expired (on save) or after a 403 (deleteResolved).
        try upgrade(to: 7, """
            CREATE TABLE IF NOT EXISTS resolved_stream(video_id TEXT NOT NULL, max_height INTEGER NOT NULL, json TEXT NOT NULL,
                expire REAL NOT NULL, PRIMARY KEY(video_id, max_height));
            """)
        try upgrade(to: 8, "CREATE TABLE IF NOT EXISTS feed_validator(channel_id TEXT PRIMARY KEY, etag TEXT, last_modified TEXT);")
        try upgrade(to: 9, """
            CREATE TABLE IF NOT EXISTS related(video_id TEXT PRIMARY KEY, fetched_at REAL NOT NULL,
                                               entries TEXT NOT NULL);
            """)
        try upgrade(to: 10, """
            CREATE TABLE IF NOT EXISTS dismissal(video_id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_id TEXT,
                                                 hides_channel INTEGER NOT NULL, at REAL NOT NULL);
            """)
        try upgrade(to: 11, """
            CREATE TABLE IF NOT EXISTS title_vector(video_id TEXT PRIMARY KEY, script TEXT NOT NULL,
                                                    vector BLOB NOT NULL, at REAL NOT NULL);
            """)
        try upgrade(to: 12, """
            CREATE TABLE IF NOT EXISTS video_text(video_id TEXT PRIMARY KEY, description TEXT NOT NULL,
                                                  fetched_at REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS e5_vector(video_id TEXT PRIMARY KEY, described INTEGER NOT NULL,
                                                 vector BLOB NOT NULL, at REAL NOT NULL);
            """)
        try upgrade(to: 13, """
            CREATE TABLE IF NOT EXISTS imported_watch(video_id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_id TEXT,
                                                      channel_name TEXT NOT NULL, watched_at REAL NOT NULL);
            """)
        try upgrade(to: 14, """
            CREATE TABLE IF NOT EXISTS sync_tombstone(kind TEXT NOT NULL, item_id TEXT NOT NULL,
                                                      deleted_at REAL NOT NULL, PRIMARY KEY(kind, item_id));
            """)
        try upgrade(to: 15, """
            ALTER TABLE history ADD COLUMN restored_at REAL;
            CREATE INDEX IF NOT EXISTS imported_watched ON imported_watch(watched_at DESC, video_id);
            -- In v14 Undo put back the row but left its deletion in place. Preserve those visible entries.
            UPDATE history SET restored_at = t.deleted_at + 0.001
            FROM sync_tombstone AS t
            WHERE t.kind = 'history' AND t.item_id = history.video_id AND t.deleted_at >= history.watched_at;
            DELETE FROM sync_tombstone WHERE kind = 'history' AND item_id IN (SELECT video_id FROM history);
            UPDATE channel SET subscribed_at = t.deleted_at + 0.001
            FROM sync_tombstone AS t
            WHERE t.kind = 'channel' AND t.item_id = channel.id AND t.deleted_at >= channel.subscribed_at;
            DELETE FROM sync_tombstone WHERE kind = 'channel' AND item_id IN (SELECT id FROM channel);
            UPDATE dismissal SET at = t.deleted_at + 0.001
            FROM sync_tombstone AS t
            WHERE t.kind = 'dismissal' AND t.item_id = dismissal.video_id AND t.deleted_at >= dismissal.at;
            DELETE FROM sync_tombstone WHERE kind = 'dismissal' AND item_id IN (SELECT video_id FROM dismissal);
            """)
    }

    private func transaction<Value: Sendable>(readOnly: Bool = false,
                                               _ body: @Sendable (SQLite) throws -> Value) throws -> Value {
        try db.withLock { db in
            try db.transaction(readOnly: readOnly) { try body(db) }
        }
    }

    // MARK: Subscriptions

    public func subscriptions() throws -> [Channel] {
        try db.withLock { db in
            try db.query("SELECT id, name, thumbnail, subscribed_at FROM channel ORDER BY name COLLATE NOCASE, id") { r in
                Channel(id: r.text(0)!, name: r.text(1)!, thumbnailURL: r.text(2).flatMap(URL.init(string:)),
                        subscribedAt: Date(timeIntervalSince1970: r.real(3)!))
            }
        }
    }

    public func upsert(_ channels: [Channel]) throws {
        _ = try transaction { try $0.saveChannels(channels, replacingExisting: true) }
    }

    /// Imports add missing subscriptions, keeping existing names, avatars and dates.
    public func addSubscriptions(_ channels: [Channel]) throws -> Int {
        try transaction { try $0.saveChannels(channels, replacingExisting: false) }
    }

    /// A FreeTube copy is a single import. Don't leave half of it applied if any database write fails.
    func importFreeTube(channels: [Channel], history: [HistoryEntry], undated: Set<String>) throws -> (channels: Int, history: Int) {
        try transaction { db in
            let added = try db.saveChannels(channels, replacingExisting: false)
            var saved = 0
            for entry in history {
                let existing = try db.query("""
                    SELECT COALESCE(restored_at, watched_at) FROM history WHERE video_id = ?
                    UNION ALL SELECT deleted_at FROM sync_tombstone WHERE kind = 'history' AND item_id = ?
                    """, [.text(entry.id), .text(entry.id)]) { $0.real(0)! }.max()
                if let existing, undated.contains(entry.id) || existing >= entry.watchedAt.timeIntervalSince1970 {
                    continue
                }
                try db.saveHistory(entry, restoring: false)
                saved += 1
            }
            return (added, saved)
        }
    }

    public func unsubscribe(channelId: String, at now: Date = .now) throws {
        try delete(.channel, id: channelId, at: now)
    }

    // MARK: History

    private static func historyRow(_ r: SQLite.Row) -> HistoryEntry {
        HistoryEntry(videoId: r.text(0)!, title: r.text(1)!, channelId: r.text(2), channelName: r.text(3)!,
                     lengthSeconds: r.int(4), publishedAt: r.real(5).map(Date.init(timeIntervalSince1970:)),
                     watchedAt: Date(timeIntervalSince1970: r.real(6)!), positionSeconds: r.real(7)!)
    }

    public func history() throws -> [HistoryEntry] {
        try db.withLock { db in
            try db.query("""
                SELECT video_id, title, channel_id, channel_name, length_seconds, published_at, watched_at, position
                FROM history ORDER BY watched_at DESC, video_id
                """, row: Self.historyRow)
        }
    }

    public func upsert(_ history: [HistoryEntry]) throws {
        try transaction { db in
            for entry in history { try db.saveHistory(entry, restoring: true) }
        }
    }

    /// An older playback callback should never undo a deletion or rewind a newer session.
    public func recordPlayback(_ entry: HistoryEntry) throws {
        try transaction { try $0.saveHistory(entry, restoring: false) }
    }

    /// Upserting the entry again undoes it.
    public func deleteHistory(videoId: String, at now: Date = .now) throws {
        try delete(.history, id: videoId, at: now)
    }

    public func historyEntry(videoId: String) throws -> HistoryEntry? {
        try db.withLock { db in
            try db.query("""
                SELECT video_id, title, channel_id, channel_name, length_seconds, published_at, watched_at, position
                FROM history WHERE video_id = ?
                """, [.text(videoId)], row: Self.historyRow).first
        }
    }

    /// Watched fraction (0...1) per video, for history rows with a position and a known length.
    public func progress() throws -> [String: Double] {
        try db.withLock { db in
            let rows = try db.query("""
                SELECT video_id, MIN(position / length_seconds, 1.0) FROM history
                WHERE position > 0 AND length_seconds > 0
                """) { r in (r.text(0)!, r.real(1)!) }
            return Dictionary(uniqueKeysWithValues: rows)
        }
    }

    // MARK: Recent playlists

    public func recentPlaylists() throws -> [RecentPlaylist] {
        try db.withLock { db in
            try db.query("""
                SELECT id, title, channel_name, video_count, opened_at FROM recent_playlist ORDER BY opened_at DESC, id
                """) { r in
                RecentPlaylist(id: r.text(0)!, title: r.text(1)!, channelName: r.text(2), videoCount: r.int(3),
                               openedAt: Date(timeIntervalSince1970: r.real(4)!))
            }
        }
    }

    public func touchPlaylist(_ p: RecentPlaylist) throws {
        try transaction { db in
            let ts = p.openedAt.timeIntervalSince1970
            // Later pages fill in the count using the original open date. The user may already
            // have removed this playlist or opened it again on a different device.
            try db.execute("""
                INSERT INTO recent_playlist(id, title, channel_name, video_count, opened_at)
                SELECT ?1, ?2, ?3, ?4, ?5 WHERE NOT EXISTS (
                    SELECT 1 FROM sync_tombstone WHERE kind = 'playlist' AND item_id = ?1 AND deleted_at >= ?5
                )
                ON CONFLICT(id) DO UPDATE SET title = excluded.title, channel_name = excluded.channel_name,
                    video_count = excluded.video_count, opened_at = excluded.opened_at
                WHERE excluded.opened_at >= recent_playlist.opened_at
                """, [.text(p.id), .text(p.title), p.channelName.map { .text($0) } ?? .null,
                      p.videoCount.map { .int($0) } ?? .null, .real(ts)])
            try db.execute("DELETE FROM sync_tombstone WHERE kind = 'playlist' AND item_id = ? AND deleted_at < ?",
                           [.text(p.id), .real(ts)])
        }
    }

    public func removePlaylist(id: String, at now: Date = .now) throws {
        try delete(.playlist, id: id, at: now)
    }

    // MARK: Feed cache

    /// Commit the videos and their HTTP validators together. A future 304 must refer to these exact rows.
    public func replaceFeed(channelId: String, videos: [FeedVideo], fetchedAt: Date,
                            validators: FeedService.Validators? = nil) throws {
        guard videos.allSatisfy({ $0.channelId == channelId }) else { throw RSSParser.Error.malformed }
        try transaction { db in
            try db.execute("DELETE FROM feed_video WHERE channel_id = ?", [.text(channelId)])
            for v in videos {
                try db.execute("""
                    INSERT OR REPLACE INTO feed_video(video_id, channel_id, channel_name, title, published_at, views, fetched_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, [.text(v.videoId), .text(v.channelId), .text(v.channelName), .text(v.title),
                          .real(v.publishedAt.timeIntervalSince1970), v.views.map { .int($0) } ?? .null,
                          .real(fetchedAt.timeIntervalSince1970)])
            }
            if let validators {
                try db.execute("INSERT OR REPLACE INTO feed_validator(channel_id, etag, last_modified) VALUES (?, ?, ?)",
                               [.text(channelId), validators.etag.map(SQLValue.text) ?? .null,
                                validators.lastModified.map(SQLValue.text) ?? .null])
            } else {
                try db.execute("DELETE FROM feed_validator WHERE channel_id = ?", [.text(channelId)])
            }
        }
    }

    /// Cached videos of subscribed channels, newest first. Unsubscribing hides a channel's videos without deleting them.
    public func feed(limit: Int = 1000) throws -> [FeedVideo] {
        try db.withLock { db in
            try db.query("""
                SELECT f.video_id, f.channel_id, c.name, f.title, f.published_at, f.views
                FROM feed_video f JOIN channel c ON c.id = f.channel_id
                ORDER BY f.published_at DESC, f.video_id LIMIT ?
                """, [.int(limit)]) { r in
                FeedVideo(videoId: r.text(0)!, channelId: r.text(1)!, channelName: r.text(2)!, title: r.text(3)!,
                          publishedAt: Date(timeIntervalSince1970: r.real(4)!), views: r.int(5))
            }
        }
    }

    // MARK: DeArrow cache

    public func branding(videoIds: [String]) throws -> [String: CachedBranding] {
        // One statement for the whole batch (ids as a JSON array), not one query per id under the lock.
        let ids = String(decoding: try JSONEncoder().encode(videoIds), as: UTF8.self)
        return try db.withLock { db in
            let rows = try db.query("""
                SELECT video_id, title, thumb_time, fetched_at FROM dearrow
                WHERE video_id IN (SELECT value FROM json_each(?))
                """, [.text(ids)]) { r in
                (r.text(0)!, CachedBranding(title: r.text(1), thumbnailTime: r.real(2),
                                            fetchedAt: Date(timeIntervalSince1970: r.real(3)!)))
            }
            return Dictionary(uniqueKeysWithValues: rows)
        }
    }

    public func saveBranding(_ b: [String: CachedBranding]) throws {
        try transaction { db in
            for (id, v) in b {
                try db.execute("""
                    INSERT OR REPLACE INTO dearrow(video_id, title, thumb_time, fetched_at) VALUES (?, ?, ?, ?)
                    """, [.text(id), v.title.map { .text($0) } ?? .null, v.thumbnailTime.map { .real($0) } ?? .null,
                          .real(v.fetchedAt.timeIntervalSince1970)])
            }
        }
    }

    // MARK: SponsorBlock

    /// The stored segments, or nil when the video was never looked up.
    public func segments(videoId: String) throws -> [SponsorSegment]? {
        let json = try db.withLock { db in
            try db.query("SELECT json FROM sponsor_segments WHERE video_id = ?", [.text(videoId)]) { $0.text(0) }.first
        }
        guard let json = json ?? nil else { return nil }
        return try JSONDecoder().decode([SponsorSegment].self, from: Data(json.utf8))
    }

    public func saveSegments(_ s: [SponsorSegment], videoId: String, fetchedAt: Date) throws {
        let json = String(decoding: try JSONEncoder().encode(s), as: UTF8.self)
        try db.withLock { db in
            try db.execute("INSERT OR REPLACE INTO sponsor_segments(video_id, json, fetched_at) VALUES (?, ?, ?)",
                           [.text(videoId), .text(json), .real(fetchedAt.timeIntervalSince1970)])
        }
    }

    // MARK: Downloads

    private static let downloadColumns = "video_id, title, channel_name, channel_id, length_seconds, state, error, bytes, added_at"

    private static func downloadRow(_ r: SQLite.Row) -> Download {
        let state: Download.State = switch r.text(5) {
        case "done": .done
        case "downloading": .downloading
        case "failed": .failed(r.text(6) ?? "")
        default: .queued
        }
        return Download(videoId: r.text(0)!, title: r.text(1)!, channelName: r.text(2)!, channelId: r.text(3),
                        lengthSeconds: r.int(4), state: state, bytes: r.int(7),
                        addedAt: Date(timeIntervalSince1970: r.real(8)!))
    }

    /// Newest first.
    public func downloads() throws -> [Download] {
        try db.withLock { db in
            try db.query("SELECT \(Self.downloadColumns) FROM download ORDER BY added_at DESC, video_id", row: Self.downloadRow)
        }
    }

    public func download(videoId: String) throws -> Download? {
        try db.withLock { db in
            try db.query("SELECT \(Self.downloadColumns) FROM download WHERE video_id = ?", [.text(videoId)], row: Self.downloadRow).first
        }
    }

    public func upsertDownload(_ d: Download) throws {
        let (state, error): (String, String?) = switch d.state {
        case .queued: ("queued", nil)
        case .downloading: ("downloading", nil)
        case .done: ("done", nil)
        case .failed(let message): ("failed", message)
        }
        try db.withLock { db in
            try db.execute("INSERT OR REPLACE INTO download(\(Self.downloadColumns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", [
                .text(d.videoId), .text(d.title), .text(d.channelName), d.channelId.map { .text($0) } ?? .null,
                d.lengthSeconds.map { .int($0) } ?? .null, .text(state), error.map { .text($0) } ?? .null,
                d.bytes.map { .int($0) } ?? .null, .real(d.addedAt.timeIntervalSince1970)])
        }
    }

    public func removeDownload(videoId: String) throws {
        try db.withLock { db in try db.execute("DELETE FROM download WHERE video_id = ?", [.text(videoId)]) }
    }

    /// Fetch all last-use dates in one query. A video played before it was saved counts from its save date.
    func downloadLastUses() throws -> [(id: String, date: Date)] {
        try db.withLock { db in
            try db.query("""
                SELECT d.video_id, MAX(d.added_at, COALESCE(h.watched_at, d.added_at))
                FROM download AS d LEFT JOIN history AS h USING(video_id)
                WHERE d.state = 'done'
                """) { ($0.text(0)!, Date(timeIntervalSince1970: $0.real(1)!)) }
        }
    }

    // MARK: Resolved streams (kept across launches until they expire)

    public func resolved(videoId: String, maxHeight: Int?) throws -> Resolved? {
        let json = try db.withLock { db in
            try db.query("SELECT json FROM resolved_stream WHERE video_id = ? AND max_height = ?",
                         [.text(videoId), .int(maxHeight ?? 0)]) { $0.text(0) }.first
        }
        guard let json = json ?? nil else { return nil }
        return try? JSONDecoder().decode(Resolved.self, from: Data(json.utf8))   // an unreadable row is a miss
    }

    public func saveResolved(_ r: Resolved, videoId: String, maxHeight: Int?, now: Date) throws {
        let json = String(decoding: try JSONEncoder().encode(r), as: UTF8.self)
        try transaction { db in
            try db.execute("DELETE FROM resolved_stream WHERE expire < ?", [.real(now.timeIntervalSince1970)])
            try db.execute("INSERT OR REPLACE INTO resolved_stream(video_id, max_height, json, expire) VALUES (?, ?, ?, ?)",
                           [.text(videoId), .int(maxHeight ?? 0), .text(json), .real(r.expire.timeIntervalSince1970)])
        }
    }

    public func deleteResolved(videoId: String) throws {
        try db.withLock { db in try db.execute("DELETE FROM resolved_stream WHERE video_id = ?", [.text(videoId)]) }
    }

    // MARK: Feed validators

    public func feedValidators(channelId: String) throws -> FeedService.Validators? {
        try db.withLock { db in
            try db.query("SELECT etag, last_modified FROM feed_validator WHERE channel_id = ?", [.text(channelId)]) {
                FeedService.Validators(etag: $0.text(0), lastModified: $0.text(1))
            }.first
        }
    }

    // MARK: Related videos

    /// The videos a watch page suggested next, as cached, and when they were fetched.
    public func related(videoId: String) throws -> (entries: [ListedEntry], fetchedAt: Date)? {
        let row = try db.withLock { db in
            try db.query("SELECT entries, fetched_at FROM related WHERE video_id = ?", [.text(videoId)]) {
                ($0.text(0), $0.real(1))
            }.first
        }
        guard let row, let json = row.0, let at = row.1,
              let entries = try? JSONDecoder().decode([ListedEntry].self, from: Data(json.utf8)) else { return nil }
        return (entries, Date(timeIntervalSince1970: at))
    }

    /// Lists older than 90 days go at the same time: nothing reads them any more.
    public func saveRelated(_ entries: [ListedEntry], videoId: String, at date: Date) throws {
        let json = String(decoding: try JSONEncoder().encode(entries), as: UTF8.self)
        try transaction { db in
            try db.execute("INSERT OR REPLACE INTO related(video_id, fetched_at, entries) VALUES (?, ?, ?)",
                           [.text(videoId), .real(date.timeIntervalSince1970), .text(json)])
            try db.execute("DELETE FROM related WHERE fetched_at < ?", [.real(date.timeIntervalSince1970 - 90 * 86400)])
        }
    }

    // MARK: Title vectors (TitleSimilarity's, so a launch doesn't embed the same titles again)

    /// Reuse a prepared primary-key lookup across a single read transaction. Decode each row directly
    /// into the result to avoid a temporary array for every video in the recommendation pool.
    private func cachedValues<Value: Sendable>(_ ids: [String], _ sql: String,
                                               decode: @Sendable (SQLite.Row) -> Value?) throws -> [String: Value] {
        guard !ids.isEmpty else { return [:] }
        @Sendable func lookup(_ db: SQLite) throws -> [String: Value] {
            var values: [String: Value] = [:]
            for id in ids {
                try db.forEachRow(sql, [.text(id)]) { values[id] = decode($0) }
            }
            return values
        }
        if ids.count == 1 { return try db.withLock { try lookup($0) } }
        return try transaction(readOnly: true, lookup)
    }

    public func titleVectors(ids: [String]) throws -> [String: (script: String, vector: [Float])] {
        try cachedValues(ids, "SELECT script, vector FROM title_vector WHERE video_id = ?") { row in
            guard let script = row.text(0), let vector = row.vector(1) else { return nil }
            return (script, vector)
        }
    }

    /// Vectors not saved again for 90 days go at the same time.
    public func saveTitleVectors(_ vectors: [(id: String, script: String, vector: [Float])], at date: Date) throws {
        try transaction { db in
            for v in vectors {
                try db.execute("INSERT OR REPLACE INTO title_vector(video_id, script, vector, at) VALUES (?, ?, ?, ?)",
                               [.text(v.id), .text(v.script), .vector(v.vector), .real(date.timeIntervalSince1970)])
            }
            try db.execute("DELETE FROM title_vector WHERE at < ?", [.real(date.timeIntervalSince1970 - 90 * 86400)])
        }
    }

    // MARK: Descriptions and e5 vectors (local AI ranking)

    /// Cleaned descriptions by video; "" means fetched and empty.
    public func descriptions(ids: [String]) throws -> [String: String] {
        try cachedValues(ids, "SELECT description FROM video_text WHERE video_id = ?") { $0.text(0) }
    }

    /// How many descriptions were fetched since `date`.
    public func descriptionCount(since date: Date) throws -> Int {
        try db.withLock { db in
            try db.query("SELECT count(*) FROM video_text WHERE fetched_at >= ?", [.real(date.timeIntervalSince1970)],
                         row: { $0.int(0) }).first.flatMap { $0 } ?? 0
        }
    }

    /// Descriptions not fetched again for 90 days go at the same time.
    public func saveDescriptions(_ d: [String: String], at date: Date) throws {
        try transaction { db in
            for (id, text) in d {
                try db.execute("INSERT OR REPLACE INTO video_text(video_id, description, fetched_at) VALUES (?, ?, ?)",
                               [.text(id), .text(text), .real(date.timeIntervalSince1970)])
            }
            try db.execute("DELETE FROM video_text WHERE fetched_at < ?", [.real(date.timeIntervalSince1970 - 90 * 86400)])
        }
    }

    /// `described`: the vector was made with the description known (possibly empty), not from the title alone.
    public func e5Vectors(ids: [String]) throws -> [String: (described: Bool, vector: [Float])] {
        try cachedValues(ids, "SELECT described, vector FROM e5_vector WHERE video_id = ?") { row in
            guard let described = row.int(0), let vector = row.vector(1) else { return nil }
            return (described != 0, vector)
        }
    }

    /// Vectors not saved again for 90 days go at the same time.
    public func saveE5Vectors(_ vectors: [(id: String, described: Bool, vector: [Float])], at date: Date) throws {
        try transaction { db in
            for v in vectors {
                try db.execute("INSERT OR REPLACE INTO e5_vector(video_id, described, vector, at) VALUES (?, ?, ?, ?)",
                               [.text(v.id), .int(v.described ? 1 : 0), .vector(v.vector), .real(date.timeIntervalSince1970)])
            }
            try db.execute("DELETE FROM e5_vector WHERE at < ?", [.real(date.timeIntervalSince1970 - 90 * 86400)])
        }
    }

    /// Cheap change check when reopening For You. Include the dates of the whole recent window
    /// because a second Takeout import or sync can update a watch behind the newest one.
    public func profileStamp() throws -> [Double] {
        try db.withLock { db in
            try db.query("""
                SELECT (SELECT COUNT(*) FROM history),
                       (SELECT TOTAL(watched_at) FROM (SELECT watched_at FROM history ORDER BY watched_at DESC LIMIT ?)),
                       (SELECT COUNT(*) FROM imported_watch),
                       (SELECT TOTAL(watched_at) FROM (SELECT watched_at FROM imported_watch ORDER BY watched_at DESC LIMIT ?)),
                       (SELECT COUNT(*) FROM dismissal), (SELECT MAX(at) FROM dismissal),
                       (SELECT COUNT(*) FROM channel), (SELECT MAX(subscribed_at) FROM channel)
                """, [.int(RecommendationProfile.window), .int(RecommendationProfile.window)]) { r in
                (0..<8).map { r.real($0) ?? 0 }
            }.first ?? []
        }
    }

    /// All watched IDs exclude repeats. Only the newest 100 distinct videos need metadata.
    /// Each table has one row per video, so its first 100 always cover its share of the result.
    public func recommendationProfile() throws -> RecommendationProfile {
        try transaction(readOnly: true) { db in
            var watched = Set<String>()
            try db.forEachRow("SELECT video_id FROM history UNION ALL SELECT video_id FROM imported_watch") {
                watched.insert($0.text(0)!)
            }
            let recent = try db.query("""
                WITH local AS (
                    SELECT video_id, title, channel_id, channel_name, length_seconds, published_at, watched_at, position, 0 AS source
                    FROM history ORDER BY watched_at DESC, video_id LIMIT ?
                ), imported AS (
                    SELECT video_id, title, channel_id, channel_name, NULL, NULL, watched_at, 0, 1
                    FROM imported_watch ORDER BY watched_at DESC, video_id LIMIT ?
                )
                SELECT * FROM local UNION ALL SELECT * FROM imported
                ORDER BY watched_at DESC, video_id, source
                """, [.int(RecommendationProfile.window), .int(RecommendationProfile.window)], row: Self.historyRow)
            return RecommendationProfile(watched: watched, recent: recent)
        }
    }

    // MARK: Imported watches (Google Takeout): For You's profile, not History

    /// Adds the watches, keeping each video's latest time; returns how many videos are new.
    @discardableResult
    public func saveImportedWatches(_ watches: [HistoryEntry]) throws -> Int {
        try db.withLock { db in
            let sql = "SELECT COUNT(*) FROM imported_watch"
            let before = try db.query(sql) { $0.int(0) ?? 0 }.first ?? 0
            try db.transaction {
                for w in watches {
                    try db.execute("""
                        INSERT INTO imported_watch(video_id, title, channel_id, channel_name, watched_at) VALUES (?, ?, ?, ?, ?)
                        ON CONFLICT(video_id) DO UPDATE SET watched_at = excluded.watched_at, title = excluded.title,
                            channel_id = COALESCE(excluded.channel_id, channel_id),
                            channel_name = COALESCE(NULLIF(excluded.channel_name, ''), channel_name)
                        WHERE excluded.watched_at > watched_at
                        """, [.text(w.videoId), .text(w.title), w.channelId.map(SQLValue.text) ?? .null,
                              .text(w.channelName), .real(w.watchedAt.timeIntervalSince1970)])
                }
            }
            return (try db.query(sql) { $0.int(0) ?? 0 }.first ?? 0) - before
        }
    }

    /// Newest first.
    public func importedWatches(limit: Int) throws -> [HistoryEntry] {
        try db.withLock { db in
            try db.query("""
                SELECT video_id, title, channel_id, channel_name, NULL, NULL, watched_at, 0 FROM imported_watch
                ORDER BY watched_at DESC, video_id LIMIT ?
                """, [.int(limit)], row: Self.historyRow)
        }
    }

    // MARK: Dismissals ("Not interested")

    public func dismiss(_ d: Dismissal) throws {
        try transaction { db in
            let ts = try db.editTimestamp(kind: .dismissal, id: d.videoId, at: d.at)
            try db.execute("INSERT OR REPLACE INTO dismissal(video_id, title, channel_id, hides_channel, at) VALUES (?, ?, ?, ?, ?)",
                           [.text(d.videoId), .text(d.title), d.channelId.map { .text($0) } ?? .null,
                            .int(d.hidesChannel ? 1 : 0), .real(ts)])
        }
    }

    /// Newest first.
    public func dismissals() throws -> [Dismissal] {
        try db.withLock { db in
            try db.query("SELECT video_id, title, channel_id, hides_channel, at FROM dismissal ORDER BY at DESC") { r in
                Dismissal(videoId: r.text(0)!, title: r.text(1)!, channelId: r.text(2), hidesChannel: r.int(3) == 1,
                          at: Date(timeIntervalSince1970: r.real(4)!))
            }
        }
    }

    public func undoDismissal(videoId: String, at now: Date = .now) throws {
        try delete(.dismissal, id: videoId, at: now)
    }

    // MARK: Device Sync

    public func tombstones() throws -> [SyncTombstone] {
        try db.withLock { try $0.tombstones() }
    }

    public func syncSnapshot(exportedAt: Date = .now) throws -> SyncSnapshot {
        try db.withLock { try $0.syncSnapshot(exportedAt: exportedAt.timeIntervalSince1970) }
    }

    /// Keep the lock across the entire merge. A watch saved between a read and a separate apply would be lost.
    @discardableResult
    public func mergeSync(with incoming: SyncSnapshot) throws -> (snapshot: SyncSnapshot, changes: SyncChangeSummary) {
        try transaction { db in
            let local = try db.syncSnapshot(exportedAt: incoming.exportedAt)
            let merged = SyncMerge.merge(local, incoming)
            let delta = SyncDelta(from: local, to: merged)
            try db.apply(delta)
            return (merged, delta.summary)
        }
    }

    /// Replaces the synced state without rewriting unchanged rows.
    public func applySync(_ snapshot: SyncSnapshot) throws {
        let canonical = SyncMerge.canonical(snapshot)
        try transaction { db in
            let local = try db.syncSnapshot(exportedAt: canonical.exportedAt)
            try db.apply(SyncDelta(from: local, to: canonical))
        }
    }

    /// Keep a deletion even if the row is absent locally. It must win against any older peer.
    private func delete(_ kind: SyncKind, id: String, at now: Date) throws {
        let sql: (timestamp: String, delete: String) = switch kind {
        case .channel:
            ("SELECT subscribed_at FROM channel WHERE id = ?", "DELETE FROM channel WHERE id = ?")
        case .history:
            ("SELECT COALESCE(restored_at, watched_at) FROM history WHERE video_id = ?", "DELETE FROM history WHERE video_id = ?")
        case .playlist:
            ("SELECT opened_at FROM recent_playlist WHERE id = ?", "DELETE FROM recent_playlist WHERE id = ?")
        case .dismissal:
            ("SELECT at FROM dismissal WHERE video_id = ?", "DELETE FROM dismissal WHERE video_id = ?")
        }
        try transaction { db in
            let existing = try db.query(sql.timestamp, [.text(id)]) { $0.real(0) }.first ?? nil
            try db.execute(sql.delete, [.text(id)])
            let deletedAt = max(now.timeIntervalSince1970, existing.map { $0 + 0.001 } ?? -.greatestFiniteMagnitude)
            try db.execute("""
                INSERT INTO sync_tombstone(kind, item_id, deleted_at) VALUES (?, ?, ?)
                ON CONFLICT(kind, item_id) DO UPDATE SET deleted_at = MAX(deleted_at, excluded.deleted_at)
                """, [.text(kind.rawValue), .text(id), .real(deletedAt)])
        }
    }

    public func counts() throws -> (channels: Int, history: Int) {
        try db.withLock { db in
            let c = try db.query("SELECT count(*) FROM channel") { $0.int(0) ?? 0 }.first ?? 0
            let h = try db.query("SELECT count(*) FROM history") { $0.int(0) ?? 0 }.first ?? 0
            return (c, h)
        }
    }
}

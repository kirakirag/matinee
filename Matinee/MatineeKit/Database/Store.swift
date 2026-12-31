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

    static var schemaVersion: Int { migrations.count }

    static func migrate(_ db: SQLite) throws {
        let version = try db.query("PRAGMA user_version") { $0.int(0) ?? 0 }.first ?? 0
        guard version <= schemaVersion else { throw DatabaseError.newerSchema(version) }
        try db.execute("PRAGMA journal_mode = WAL")
        // With WAL this can't corrupt the file; a power loss may only drop the last commits (a history position, a
        // cache row). FULL syncs on every commit: once per channel on a feed refresh, per DeArrow prefix, and on the
        // main thread for each history save during playback.
        try db.execute("PRAGMA synchronous = NORMAL")
        for (index, script) in migrations.enumerated() where index >= version {
            try db.transaction { try db.executeScript(script + "\nPRAGMA user_version = \(index + 1);") }
        }
    }

    /// Each database version's changes, applied in order. Released ones never change; new ones go at the end.
    private static let migrations = [
        """
        CREATE TABLE channel(id TEXT PRIMARY KEY, name TEXT NOT NULL, thumbnail TEXT, subscribed_at REAL NOT NULL);
        CREATE TABLE history(video_id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_id TEXT,
            channel_name TEXT NOT NULL, length_seconds INTEGER, published_at REAL,
            watched_at REAL NOT NULL, position REAL NOT NULL);
        CREATE INDEX history_watched ON history(watched_at DESC);
        """,
        """
        CREATE TABLE feed_video(video_id TEXT PRIMARY KEY, channel_id TEXT NOT NULL, channel_name TEXT NOT NULL,
            title TEXT NOT NULL, published_at REAL NOT NULL, views INTEGER, fetched_at REAL NOT NULL);
        CREATE INDEX feed_published ON feed_video(published_at DESC);
        CREATE TABLE dearrow(video_id TEXT PRIMARY KEY, title TEXT, thumb_time REAL, fetched_at REAL NOT NULL);
        """,
        """
        CREATE TABLE recent_playlist(id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_name TEXT,
            video_count INTEGER, opened_at REAL NOT NULL);
        """,
        "CREATE TABLE sponsor_segments(video_id TEXT PRIMARY KEY, json TEXT NOT NULL, fetched_at REAL NOT NULL);",
        """
        CREATE TABLE download(video_id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_name TEXT NOT NULL,
            channel_id TEXT, length_seconds INTEGER, state TEXT NOT NULL, error TEXT, bytes INTEGER,
            added_at REAL NOT NULL);
        """,
        "CREATE INDEX IF NOT EXISTS feed_channel ON feed_video(channel_id);",
        """
        CREATE TABLE IF NOT EXISTS resolved_stream(video_id TEXT NOT NULL, max_height INTEGER NOT NULL, json TEXT NOT NULL,
            expire REAL NOT NULL, PRIMARY KEY(video_id, max_height));
        """,
        "CREATE TABLE IF NOT EXISTS feed_validator(channel_id TEXT PRIMARY KEY, etag TEXT, last_modified TEXT);",
        """
        CREATE TABLE IF NOT EXISTS related(video_id TEXT PRIMARY KEY, fetched_at REAL NOT NULL,
                                           entries TEXT NOT NULL);
        """,
        """
        CREATE TABLE IF NOT EXISTS dismissal(video_id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_id TEXT,
                                             hides_channel INTEGER NOT NULL, at REAL NOT NULL);
        """,
        """
        CREATE TABLE IF NOT EXISTS title_vector(video_id TEXT PRIMARY KEY, script TEXT NOT NULL,
                                                vector BLOB NOT NULL, at REAL NOT NULL);
        """,
        """
        CREATE TABLE IF NOT EXISTS video_text(video_id TEXT PRIMARY KEY, description TEXT NOT NULL,
                                              fetched_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS e5_vector(video_id TEXT PRIMARY KEY, described INTEGER NOT NULL,
                                             vector BLOB NOT NULL, at REAL NOT NULL);
        """,
        """
        CREATE TABLE IF NOT EXISTS imported_watch(video_id TEXT PRIMARY KEY, title TEXT NOT NULL, channel_id TEXT,
                                                  channel_name TEXT NOT NULL, watched_at REAL NOT NULL);
        """,
        """
        CREATE TABLE IF NOT EXISTS sync_tombstone(kind TEXT NOT NULL, item_id TEXT NOT NULL,
                                                  deleted_at REAL NOT NULL, PRIMARY KEY(kind, item_id));
        """,
        """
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
        """,
        "ALTER TABLE download ADD COLUMN sound_only INTEGER NOT NULL DEFAULT 0;",
    ]

    private func read<T: Sendable>(_ body: @Sendable (SQLite) throws -> T) throws -> T { try db.withLock { try body($0) } }

    private func rows<T: Sendable>(_ sql: String, _ values: (any SQLConvertible)?..., row: @Sendable (SQLite.Row) throws -> T) throws -> [T] {
        let values = values.map(\.sql)
        return try db.withLock { try $0.query(sql, values, row: row) }
    }

    private func run(_ sql: String, _ values: (any SQLConvertible)?...) throws {
        let values = values.map(\.sql)
        try db.withLock { try $0.execute(sql, values) }
    }

    private func write<T: Sendable>(_ body: @Sendable (SQLite) throws -> T) throws -> T {
        try db.withLock { db in try db.transaction { try body(db) } }
    }

    private static func json(_ value: some Encodable) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }

    // MARK: Subscriptions

    public func subscriptions() throws -> [Channel] {
        try rows("SELECT id, name, thumbnail, subscribed_at FROM channel ORDER BY name COLLATE NOCASE, id") { r in
            Channel(id: r.text(0)!, name: r.text(1)!, thumbnailURL: r.text(2).flatMap(URL.init(string:)),
                    subscribedAt: r.date(3)!)
        }
    }

    public func upsert(_ channels: [Channel]) throws {
        try write { db in _ = try db.saveChannels(channels, replacingExisting: true) }
    }

    /// Imports add missing subscriptions, keeping existing names, avatars and dates.
    public func addSubscriptions(_ channels: [Channel]) throws -> Int {
        try write { db in try db.saveChannels(channels, replacingExisting: false) }
    }

    /// A FreeTube copy is a single import. Don't leave half of it applied if any database write fails.
    func importFreeTube(channels: [Channel], history: [HistoryEntry], undated: Set<String>) throws -> (channels: Int, history: Int) {
        try write { db in
            let added = try db.saveChannels(channels, replacingExisting: false)
            var saved = 0
            for entry in history {
                let existing = try db.query("""
                    SELECT COALESCE(restored_at, watched_at) FROM history WHERE video_id = ?
                    UNION ALL SELECT deleted_at FROM sync_tombstone WHERE kind = 'history' AND item_id = ?
                    """, entry.id, entry.id) { $0.real(0)! }.max()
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
        try write { try $0.remove(.channel, id: channelId, at: now) }
    }

    // MARK: History

    private static func historyRow(_ r: SQLite.Row) -> HistoryEntry {
        HistoryEntry(videoId: r.text(0)!, title: r.text(1)!, channelId: r.text(2), channelName: r.text(3)!,
                     lengthSeconds: r.int(4), publishedAt: r.date(5),
                     watchedAt: r.date(6)!, positionSeconds: r.real(7)!)
    }

    public func history() throws -> [HistoryEntry] {
        try rows("""
            SELECT video_id, title, channel_id, channel_name, length_seconds, published_at, watched_at, position
            FROM history ORDER BY watched_at DESC, video_id
            """, row: Self.historyRow)
    }

    public func upsert(_ history: [HistoryEntry]) throws {
        try write { db in
            for entry in history { try db.saveHistory(entry, restoring: true) }
        }
    }

    /// An older playback callback should never undo a deletion or rewind a newer session.
    public func recordPlayback(_ entry: HistoryEntry) throws {
        try write { db in try db.saveHistory(entry, restoring: false) }
    }

    /// Upserting the entry again undoes it.
    public func deleteHistory(videoId: String, at now: Date = .now) throws {
        try write { try $0.remove(.history, id: videoId, at: now) }
    }

    public func historyEntry(videoId: String) throws -> HistoryEntry? {
        try rows("""
            SELECT video_id, title, channel_id, channel_name, length_seconds, published_at, watched_at, position
            FROM history WHERE video_id = ?
            """, videoId, row: Self.historyRow).first
    }

    /// Watched fraction (0...1) per video, for history rows with a position and a known length.
    public func progress() throws -> [String: Double] {
        try read { db in
            let rows = try db.query("""
                SELECT video_id, MIN(position / length_seconds, 1.0) FROM history
                WHERE position > 0 AND length_seconds > 0
                """) { r in (r.text(0)!, r.real(1)!) }
            return Dictionary(uniqueKeysWithValues: rows)
        }
    }

    // MARK: Recent playlists

    public func recentPlaylists() throws -> [RecentPlaylist] {
        try rows("""
            SELECT id, title, channel_name, video_count, opened_at FROM recent_playlist ORDER BY opened_at DESC, id
            """) { r in
            RecentPlaylist(id: r.text(0)!, title: r.text(1)!, channelName: r.text(2), videoCount: r.int(3),
                           openedAt: r.date(4)!)
        }
    }

    public func touchPlaylist(_ p: RecentPlaylist) throws {
        try write { db in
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
                """, p.id, p.title, p.channelName, p.videoCount, ts)
            try db.execute("DELETE FROM sync_tombstone WHERE kind = 'playlist' AND item_id = ? AND deleted_at < ?", p.id, ts)
        }
    }

    public func removePlaylist(id: String, at now: Date = .now) throws {
        try write { try $0.remove(.playlist, id: id, at: now) }
    }

    // MARK: Feed cache

    /// Commit the videos and their HTTP validators together. A future 304 must refer to these exact rows.
    public func replaceFeed(channelId: String, videos: [FeedVideo], fetchedAt: Date,
                            validators: FeedService.Validators? = nil) throws {
        guard videos.allSatisfy({ $0.channelId == channelId }) else { throw RSSParser.Error.malformed }
        try write { db in
            try db.execute("DELETE FROM feed_video WHERE channel_id = ?", channelId)
            for v in videos {
                try db.execute("""
                    INSERT OR REPLACE INTO feed_video(video_id, channel_id, channel_name, title, published_at, views, fetched_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, v.videoId, v.channelId, v.channelName, v.title, v.publishedAt, v.views, fetchedAt)
            }
            if let validators {
                try db.execute("INSERT OR REPLACE INTO feed_validator(channel_id, etag, last_modified) VALUES (?, ?, ?)",
                    channelId, validators.etag, validators.lastModified)
            } else {
                try db.execute("DELETE FROM feed_validator WHERE channel_id = ?", channelId)
            }
        }
    }

    /// Cached videos of subscribed channels, newest first. Unsubscribing hides a channel's videos without deleting them.
    public func feed(limit: Int = 1000) throws -> [FeedVideo] {
        try rows("""
            SELECT f.video_id, f.channel_id, c.name, f.title, f.published_at, f.views
            FROM feed_video f JOIN channel c ON c.id = f.channel_id
            ORDER BY f.published_at DESC, f.video_id LIMIT ?
            """, limit) { r in
            FeedVideo(videoId: r.text(0)!, channelId: r.text(1)!, channelName: r.text(2)!, title: r.text(3)!,
                      publishedAt: r.date(4)!, views: r.int(5))
        }
    }

    // MARK: DeArrow cache

    public func branding(videoIds: [String]) throws -> [String: CachedBranding] {
        // One statement for the whole batch (ids as a JSON array), not one query per id under the lock.
        let ids = try Self.json(videoIds)
        return try read { db in
            let rows = try db.query("""
                SELECT video_id, title, thumb_time, fetched_at FROM dearrow
                WHERE video_id IN (SELECT value FROM json_each(?))
                """, ids) { r in
                (r.text(0)!, CachedBranding(title: r.text(1), thumbnailTime: r.real(2),
                                            fetchedAt: r.date(3)!))
            }
            return Dictionary(uniqueKeysWithValues: rows)
        }
    }

    public func saveBranding(_ b: [String: CachedBranding]) throws {
        try write { db in
            for (id, v) in b {
                try db.execute("""
                    INSERT OR REPLACE INTO dearrow(video_id, title, thumb_time, fetched_at) VALUES (?, ?, ?, ?)
                    """, id, v.title, v.thumbnailTime, v.fetchedAt)
            }
        }
    }

    // MARK: SponsorBlock

    /// The stored segments, or nil when the video was never looked up.
    public func segments(videoId: String) throws -> [SponsorSegment]? {
        let json = try rows("SELECT json FROM sponsor_segments WHERE video_id = ?", videoId) { $0.text(0) }.first
        guard let json = json ?? nil else { return nil }
        return try JSONDecoder().decode([SponsorSegment].self, from: Data(json.utf8))
    }

    public func saveSegments(_ s: [SponsorSegment], videoId: String, fetchedAt: Date) throws {
        let json = try Self.json(s)
        try run("INSERT OR REPLACE INTO sponsor_segments(video_id, json, fetched_at) VALUES (?, ?, ?)",
            videoId, json, fetchedAt)
    }

    // MARK: Downloads

    private static let downloadColumns = "video_id, title, channel_name, channel_id, length_seconds, state, error, bytes, added_at, sound_only"

    private static func downloadRow(_ r: SQLite.Row) -> Download {
        let state: Download.State = switch r.text(5) {
        case "done": .done
        case "downloading": .downloading
        case "failed": .failed(r.text(6) ?? "")
        default: .queued
        }
        return Download(videoId: r.text(0)!, title: r.text(1)!, channelName: r.text(2)!, channelId: r.text(3),
                        lengthSeconds: r.int(4), state: state, bytes: r.int(7),
                        addedAt: r.date(8)!, soundOnly: r.int(9) == 1)
    }

    /// Newest first.
    public func downloads() throws -> [Download] {
        try rows("SELECT \(Self.downloadColumns) FROM download ORDER BY added_at DESC, video_id", row: Self.downloadRow)
    }

    public func download(videoId: String) throws -> Download? {
        try rows("SELECT \(Self.downloadColumns) FROM download WHERE video_id = ?", videoId, row: Self.downloadRow).first
    }

    public func upsertDownload(_ d: Download) throws {
        let (state, error): (String, String?) = switch d.state {
        case .queued: ("queued", nil)
        case .downloading: ("downloading", nil)
        case .done: ("done", nil)
        case .failed(let message): ("failed", message)
        }
        try run("INSERT OR REPLACE INTO download(\(Self.downloadColumns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            d.videoId, d.title, d.channelName, d.channelId, d.lengthSeconds, state, error, d.bytes, d.addedAt, d.soundOnly ? 1 : 0)
    }

    public func removeDownload(videoId: String) throws {
        try run("DELETE FROM download WHERE video_id = ?", videoId)
    }

    /// Fetch all last-use dates in one query. A video played before it was saved counts from its save date.
    func downloadLastUses() throws -> [(id: String, soundOnly: Bool, date: Date)] {
        try rows("""
            SELECT d.video_id, d.sound_only, MAX(d.added_at, COALESCE(h.watched_at, d.added_at))
            FROM download AS d LEFT JOIN history AS h USING(video_id)
            WHERE d.state = 'done'
            """) { ($0.text(0)!, $0.int(1) == 1, $0.date(2)!) }
    }

    // MARK: Resolved streams (kept across launches until they expire)

    public func resolved(videoId: String, maxHeight: Int?) throws -> Resolved? {
        let json = try rows("SELECT json FROM resolved_stream WHERE video_id = ? AND max_height = ?", videoId, maxHeight ?? 0) { $0.text(0) }.first
        guard let json = json ?? nil else { return nil }
        return try? JSONDecoder().decode(Resolved.self, from: Data(json.utf8))   // an unreadable row is a miss
    }

    public func saveResolved(_ r: Resolved, videoId: String, maxHeight: Int?, now: Date) throws {
        let json = try Self.json(r)
        try write { db in
            try db.execute("DELETE FROM resolved_stream WHERE expire < ?", now)
            try db.execute("INSERT OR REPLACE INTO resolved_stream(video_id, max_height, json, expire) VALUES (?, ?, ?, ?)",
                videoId, maxHeight ?? 0, json, r.expire)
        }
    }

    public func deleteResolved(videoId: String) throws {
        try run("DELETE FROM resolved_stream WHERE video_id = ?", videoId)
    }

    // MARK: Feed validators

    public func feedValidators(channelId: String) throws -> FeedService.Validators? {
        try rows("SELECT etag, last_modified FROM feed_validator WHERE channel_id = ?", channelId) {
            FeedService.Validators(etag: $0.text(0), lastModified: $0.text(1))
        }.first
    }

    // MARK: Related videos

    /// The videos a watch page suggested next, as cached, and when they were fetched.
    public func related(videoId: String) throws -> (entries: [ListedEntry], fetchedAt: Date)? {
        let row = try rows("SELECT entries, fetched_at FROM related WHERE video_id = ?", videoId) {
            ($0.text(0), $0.real(1))
        }.first
        guard let row, let json = row.0, let at = row.1,
              let entries = try? JSONDecoder().decode([ListedEntry].self, from: Data(json.utf8)) else { return nil }
        return (entries, Date(timeIntervalSince1970: at))
    }

    /// Lists older than 90 days go at the same time: nothing reads them any more.
    public func saveRelated(_ entries: [ListedEntry], videoId: String, at date: Date) throws {
        let json = try Self.json(entries)
        try write { db in
            try db.execute("INSERT OR REPLACE INTO related(video_id, fetched_at, entries) VALUES (?, ?, ?)",
                videoId, date, json)
            try db.expire("related", by: "fetched_at", at: date)
        }
    }

    // MARK: Title vectors (TitleSimilarity's, so a launch doesn't embed the same titles again)

    public func titleVectors(ids: [String]) throws -> [String: (script: String, vector: [Float])] {
        try cached(ids, "SELECT script, vector FROM title_vector WHERE video_id = ?") { r in
            if let script = r.text(0), let vector = r.vector(1) { (script, vector) } else { nil }
        }
    }

    /// Vectors not saved again for 90 days go at the same time.
    public func saveTitleVectors(_ vectors: [(id: String, script: String, vector: [Float])], at date: Date) throws {
        try write { db in
            for v in vectors {
                try db.execute("INSERT OR REPLACE INTO title_vector(video_id, script, vector, at) VALUES (?, ?, ?, ?)",
                    v.id, v.script, v.vector, date)
            }
            try db.expire("title_vector", by: "at", at: date)
        }
    }

    // MARK: Descriptions and e5 vectors (local AI ranking)

    /// Cleaned descriptions by video; "" means fetched and empty.
    public func descriptions(ids: [String]) throws -> [String: String] {
        try cached(ids, "SELECT description FROM video_text WHERE video_id = ?") { $0.text(0) }
    }

    /// How many descriptions were fetched since `date`.
    public func descriptionCount(since date: Date) throws -> Int {
        try rows("SELECT count(*) FROM video_text WHERE fetched_at >= ?", date) { $0.int(0)! }.first ?? 0
    }

    /// Descriptions not fetched again for 90 days go at the same time.
    public func saveDescriptions(_ d: [String: String], at date: Date) throws {
        try write { db in
            for (id, text) in d {
                try db.execute("INSERT OR REPLACE INTO video_text(video_id, description, fetched_at) VALUES (?, ?, ?)",
                    id, text, date)
            }
            try db.expire("video_text", by: "fetched_at", at: date)
        }
    }

    /// `described`: the vector was made with the description known (possibly empty), not from the title alone.
    public func e5Vectors(ids: [String]) throws -> [String: (described: Bool, vector: [Float])] {
        try cached(ids, "SELECT described, vector FROM e5_vector WHERE video_id = ?") { r in
            if let described = r.bool(0), let vector = r.vector(1) { (described, vector) } else { nil }
        }
    }

    /// One row per video, looked up by ID; videos without one are left out.
    private func cached<T: Sendable>(_ ids: [String], _ sql: String, row: @Sendable (SQLite.Row) -> T?) throws -> [String: T] {
        try read { db in
            try db.transaction(readOnly: true) {
                var out: [String: T] = [:]
                for id in ids { out[id] = try db.query(sql, id, row: row).first ?? nil }
                return out
            }
        }
    }

    /// Vectors not saved again for 90 days go at the same time.
    public func saveE5Vectors(_ vectors: [(id: String, described: Bool, vector: [Float])], at date: Date) throws {
        try write { db in
            for v in vectors {
                try db.execute("INSERT OR REPLACE INTO e5_vector(video_id, described, vector, at) VALUES (?, ?, ?, ?)",
                    v.id, v.described, v.vector, date)
            }
            try db.expire("e5_vector", by: "at", at: date)
        }
    }

    /// Cheap change check when reopening For You. Include the dates of the whole recent window
    /// because a second Takeout import or sync can update a watch behind the newest one.
    public func profileStamp() throws -> [Double] {
        try rows("""
            SELECT (SELECT COUNT(*) FROM history),
                   (SELECT TOTAL(watched_at) FROM (SELECT watched_at FROM history ORDER BY watched_at DESC LIMIT ?)),
                   (SELECT COUNT(*) FROM imported_watch),
                   (SELECT TOTAL(watched_at) FROM (SELECT watched_at FROM imported_watch ORDER BY watched_at DESC LIMIT ?)),
                   (SELECT COUNT(*) FROM dismissal), (SELECT MAX(at) FROM dismissal),
                   (SELECT COUNT(*) FROM channel), (SELECT MAX(subscribed_at) FROM channel)
            """, RecommendationProfile.window, RecommendationProfile.window) { r in
            (0..<8).map { r.real($0) ?? 0 }
        }.first ?? []
    }

    /// All watched IDs exclude repeats. Only the newest 100 distinct videos need metadata.
    /// Each table has one row per video, so its first 100 always cover its share of the result.
    public func recommendationProfile() throws -> RecommendationProfile {
        try read { db in
            try db.transaction(readOnly: true) {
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
                    """, RecommendationProfile.window, RecommendationProfile.window, row: Self.historyRow)
                return RecommendationProfile(watched: watched, recent: recent)
            }
        }
    }

    // MARK: Imported watches (Google Takeout): For You's profile, not History

    /// Adds the watches, keeping each video's latest time; returns how many videos are new.
    @discardableResult
    public func saveImportedWatches(_ watches: [HistoryEntry]) throws -> Int {
        try read { db in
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
                        """, w.videoId, w.title, w.channelId, w.channelName, w.watchedAt)
                }
            }
            return (try db.query(sql) { $0.int(0) ?? 0 }.first ?? 0) - before
        }
    }

    /// Newest first.
    public func importedWatches(limit: Int) throws -> [HistoryEntry] {
        try rows("""
            SELECT video_id, title, channel_id, channel_name, NULL, NULL, watched_at, 0 FROM imported_watch
            ORDER BY watched_at DESC, video_id LIMIT ?
            """, limit, row: Self.historyRow)
    }

    // MARK: Dismissals ("Not interested")

    public func dismiss(_ d: Dismissal) throws {
        try write { db in
            let ts = try db.editTimestamp(kind: .dismissal, id: d.videoId, at: d.at)
            try db.execute("INSERT OR REPLACE INTO dismissal(video_id, title, channel_id, hides_channel, at) VALUES (?, ?, ?, ?, ?)",
                d.videoId, d.title, d.channelId, d.hidesChannel, ts)
        }
    }

    /// Newest first.
    public func dismissals() throws -> [Dismissal] {
        try rows("SELECT video_id, title, channel_id, hides_channel, at FROM dismissal ORDER BY at DESC") { r in
            Dismissal(videoId: r.text(0)!, title: r.text(1)!, channelId: r.text(2), hidesChannel: r.bool(3)!,
                      at: r.date(4)!)
        }
    }

    public func undoDismissal(videoId: String, at now: Date = .now) throws {
        try write { try $0.remove(.dismissal, id: videoId, at: now) }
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
        try write { db in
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
        try write { db in
            let local = try db.syncSnapshot(exportedAt: canonical.exportedAt)
            try db.apply(SyncDelta(from: local, to: canonical))
        }
    }

    public func counts() throws -> (channels: Int, history: Int) {
        try read { db in
            let c = try db.query("SELECT count(*) FROM channel") { $0.int(0) ?? 0 }.first ?? 0
            let h = try db.query("SELECT count(*) FROM history") { $0.int(0) ?? 0 }.first ?? 0
            return (c, h)
        }
    }
}

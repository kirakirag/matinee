import Foundation

private extension SyncKind {
    /// Where its rows are: the table, its key, and when a row last changed.
    var table: (name: String, key: String, changed: String) {
        switch self {
        case .history: ("history", "video_id", "COALESCE(restored_at, watched_at)")
        case .channel: ("channel", "id", "subscribed_at")
        case .dismissal: ("dismissal", "video_id", "at")
        case .playlist: ("recent_playlist", "id", "opened_at")
        }
    }
}

extension SQLite {
    func delete(_ kind: SyncKind, id: String) throws {
        try execute("DELETE FROM \(kind.table.name) WHERE \(kind.table.key) = ?", id)
    }

    /// Deletes a row and leaves a tombstone newer than it, so the deletion reaches the other devices.
    func remove(_ kind: SyncKind, id: String, at now: Date) throws {
        let (table, key, changed) = kind.table
        let existing = try query("SELECT \(changed) FROM \(table) WHERE \(key) = ?", id) { $0.real(0) }.first ?? nil
        try delete(kind, id: id)
        try execute("""
            INSERT INTO sync_tombstone(kind, item_id, deleted_at) VALUES (?, ?, ?)
            ON CONFLICT(kind, item_id) DO UPDATE SET deleted_at = MAX(deleted_at, excluded.deleted_at)
            """, kind.rawValue, id, max(now.timeIntervalSince1970, existing.map { $0 + 0.001 } ?? -.greatestFiniteMagnitude))
    }

    /// Drops a cache's rows not saved again for 90 days.
    func expire(_ table: String, by column: String, at now: Date) throws {
        try execute("DELETE FROM \(table) WHERE \(column) < ?", now.addingTimeInterval(-90 * 86400))
    }

    /// An explicit user edit supersedes an earlier deletion, even if a peer's clock is ahead.
    func editTimestamp(kind: SyncKind, id: String, at date: Date) throws -> Double {
        let deletion = try query("""
            DELETE FROM sync_tombstone WHERE kind = ? AND item_id = ? RETURNING deleted_at
            """, kind.rawValue, id) { $0.real(0)! }.first
        return max(date.timeIntervalSince1970, deletion.map { $0 + 0.001 } ?? -.infinity)
    }

    func saveChannels(_ channels: [Channel], replacingExisting: Bool) throws -> Int {
        var saved = 0
        for channel in channels {
            if !replacingExisting,
               try query("SELECT 1 FROM channel WHERE id = ?", channel.id, row: { _ in true }).first == true {
                continue
            }
            let ts = try editTimestamp(kind: .channel, id: channel.id, at: channel.subscribedAt)
            try execute("""
                INSERT INTO channel(id, name, thumbnail, subscribed_at) VALUES (?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name = excluded.name, thumbnail = excluded.thumbnail,
                    subscribed_at = excluded.subscribed_at
                """, channel.id, channel.name, channel.thumbnailURL?.absoluteString, ts)
            saved += 1
        }
        return saved
    }

    /// Undo can restore a deleted entry with its original date. A delayed playback save or an import
    /// must respect a newer deletion, a later watch and a later undo.
    func saveHistory(_ h: HistoryEntry, restoring: Bool) throws {
        let ts = h.watchedAt.timeIntervalSince1970
        let deletion = try query("""
            SELECT deleted_at FROM sync_tombstone WHERE kind = 'history' AND item_id = ?
            """, h.videoId) { $0.real(0)! }.first
        if let deletion {
            guard restoring || ts > deletion else { return }
            try execute("DELETE FROM sync_tombstone WHERE kind = 'history' AND item_id = ?", h.videoId)
        }
        let restored = deletion.flatMap { $0 >= ts ? max(Date.now.timeIntervalSince1970, $0 + 0.001) : nil }
        try execute("""
            INSERT INTO history(video_id, title, channel_id, channel_name, length_seconds, published_at,
                watched_at, position, restored_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(video_id) DO UPDATE SET title = excluded.title, channel_id = excluded.channel_id,
                channel_name = excluded.channel_name, length_seconds = COALESCE(excluded.length_seconds, length_seconds),
                published_at = COALESCE(excluded.published_at, published_at), watched_at = excluded.watched_at,
                position = excluded.position, restored_at = excluded.restored_at
            WHERE excluded.watched_at >= COALESCE(history.restored_at, history.watched_at)
            """, h.videoId, h.title, h.channelId, h.channelName, h.lengthSeconds, h.publishedAt, ts, h.positionSeconds, restored)
    }
}

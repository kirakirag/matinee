import Foundation

extension SQLite {
    /// An explicit user edit supersedes an earlier deletion, even if a peer's clock is ahead.
    func editTimestamp(kind: SyncKind, id: String, at date: Date) throws -> Double {
        let deletion = try query("""
            DELETE FROM sync_tombstone WHERE kind = ? AND item_id = ? RETURNING deleted_at
            """, [.text(kind.rawValue), .text(id)]) { $0.real(0)! }.first
        return max(date.timeIntervalSince1970, deletion.map { $0 + 0.001 } ?? -.infinity)
    }

    func saveChannels(_ channels: [Channel], replacingExisting: Bool) throws -> Int {
        var saved = 0
        for channel in channels {
            if !replacingExisting,
               try query("SELECT 1 FROM channel WHERE id = ?", [.text(channel.id)], row: { _ in true }).first == true {
                continue
            }
            let ts = try editTimestamp(kind: .channel, id: channel.id, at: channel.subscribedAt)
            try execute("""
                INSERT INTO channel(id, name, thumbnail, subscribed_at) VALUES (?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name = excluded.name, thumbnail = excluded.thumbnail,
                    subscribed_at = excluded.subscribed_at
                """, [.text(channel.id), .text(channel.name),
                      channel.thumbnailURL.map { .text($0.absoluteString) } ?? .null, .real(ts)])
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
            """, [.text(h.videoId)]) { $0.real(0)! }.first
        if let deletion {
            guard restoring || ts > deletion else { return }
            try execute("DELETE FROM sync_tombstone WHERE kind = 'history' AND item_id = ?", [.text(h.videoId)])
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
            """, [.text(h.videoId), .text(h.title), h.channelId.map(SQLValue.text) ?? .null, .text(h.channelName),
                  h.lengthSeconds.map(SQLValue.int) ?? .null,
                  h.publishedAt.map { .real($0.timeIntervalSince1970) } ?? .null,
                  .real(ts), .real(h.positionSeconds), restored.map(SQLValue.real) ?? .null])
    }
}

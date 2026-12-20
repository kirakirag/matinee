import Foundation

/// Sync uses the connection already locked by Store. A merge reads and writes in the same SQLite transaction.
extension SQLite {
    func tombstones() throws -> [SyncTombstone] {
        try query("SELECT kind, item_id, deleted_at FROM sync_tombstone ORDER BY kind, item_id") { r in
            r.text(0).flatMap(SyncKind.init(rawValue:)).map {
                SyncTombstone(kind: $0, itemId: r.text(1)!, deletedAt: r.real(2)!)
            }
        }.compactMap { $0 }
    }

    func syncSnapshot(exportedAt: Double, sourceDeviceName: String? = nil) throws -> SyncSnapshot {
        let channels = try query("SELECT id, name, thumbnail, subscribed_at FROM channel ORDER BY id") { r in
            SyncChannel(id: r.text(0)!, name: r.text(1)!, thumbnailURL: r.text(2), subscribedAt: r.real(3)!)
        }
        let history = try query("""
            SELECT video_id, title, channel_id, channel_name, length_seconds, published_at, watched_at, position, restored_at
            FROM history ORDER BY video_id
            """) { r in
            SyncHistoryEntry(videoId: r.text(0)!, title: r.text(1)!, channelId: r.text(2), channelName: r.text(3)!,
                             lengthSeconds: r.int(4), publishedAt: r.real(5), watchedAt: r.real(6)!,
                             positionSeconds: r.real(7)!, restoredAt: r.real(8))
        }
        let dismissals = try query("""
            SELECT video_id, title, channel_id, hides_channel, at FROM dismissal ORDER BY video_id
            """) { r in
            SyncDismissal(videoId: r.text(0)!, title: r.text(1)!, channelId: r.text(2),
                          hidesChannel: r.int(3) == 1, at: r.real(4)!)
        }
        let playlists = try query("""
            SELECT id, title, channel_name, video_count, opened_at FROM recent_playlist ORDER BY id
            """) { r in
            SyncPlaylist(id: r.text(0)!, title: r.text(1)!, channelName: r.text(2),
                         videoCount: r.int(3), openedAt: r.real(4)!)
        }
        return SyncSnapshot(exportedAt: exportedAt, sourceDeviceName: sourceDeviceName, history: history, channels: channels,
                            dismissals: dismissals, playlists: playlists, tombstones: try tombstones())
    }

    func apply(_ delta: SyncDelta) throws {
        for id in delta.channels.removals {
            try execute("DELETE FROM channel WHERE id = ?", [.text(id)])
        }
        for c in delta.channels.upserts {
            try execute("""
                INSERT OR REPLACE INTO channel(id, name, thumbnail, subscribed_at) VALUES (?, ?, ?, ?)
                """, [.text(c.id), .text(c.name), c.thumbnailURL.map(SQLValue.text) ?? .null, .real(c.subscribedAt)])
        }
        for id in delta.history.removals {
            try execute("DELETE FROM history WHERE video_id = ?", [.text(id)])
        }
        for h in delta.history.upserts {
            try execute("""
                INSERT OR REPLACE INTO history(video_id, title, channel_id, channel_name, length_seconds,
                    published_at, watched_at, position, restored_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.text(h.videoId), .text(h.title), h.channelId.map(SQLValue.text) ?? .null,
                      .text(h.channelName), h.lengthSeconds.map(SQLValue.int) ?? .null,
                      h.publishedAt.map(SQLValue.real) ?? .null, .real(h.watchedAt), .real(h.positionSeconds),
                      h.restoredAt.map(SQLValue.real) ?? .null])
        }
        for id in delta.dismissals.removals {
            try execute("DELETE FROM dismissal WHERE video_id = ?", [.text(id)])
        }
        for d in delta.dismissals.upserts {
            try execute("""
                INSERT OR REPLACE INTO dismissal(video_id, title, channel_id, hides_channel, at) VALUES (?, ?, ?, ?, ?)
                """, [.text(d.videoId), .text(d.title), d.channelId.map(SQLValue.text) ?? .null,
                      .int(d.hidesChannel ? 1 : 0), .real(d.at)])
        }
        for id in delta.playlists.removals {
            try execute("DELETE FROM recent_playlist WHERE id = ?", [.text(id)])
        }
        for p in delta.playlists.upserts {
            try execute("""
                INSERT OR REPLACE INTO recent_playlist(id, title, channel_name, video_count, opened_at) VALUES (?, ?, ?, ?, ?)
                """, [.text(p.id), .text(p.title), p.channelName.map(SQLValue.text) ?? .null,
                      p.videoCount.map(SQLValue.int) ?? .null, .real(p.openedAt)])
        }
        for key in delta.tombstones.removals {
            try execute("DELETE FROM sync_tombstone WHERE kind = ? AND item_id = ?", [.text(key.kind.rawValue), .text(key.itemId)])
        }
        for t in delta.tombstones.upserts {
            try execute("""
                INSERT OR REPLACE INTO sync_tombstone(kind, item_id, deleted_at) VALUES (?, ?, ?)
                """, [.text(t.kind.rawValue), .text(t.itemId), .real(t.deletedAt)])
        }
    }
}

import Foundation

/// Last-writer-wins merge for two device snapshots.
///
/// Rules:
/// - For each `(kind, itemId)`, the newest tombstone (`max(deletedAt)`) wins over any live record with
///   `liveTimestamp <= deletedAt` (equal timestamps favor the tombstone deterministically).
/// - When both snapshots carry a live record for the same key:
///   - History uses the last watch or undo time. Length, publication time and channel ID
///     fall back to the other side if the winner is `nil`. Ties break deterministically.
///   - `channel`: latest `subscribedAt` wins; `thumbnailURL` falls back if the winner is `nil`.
///   - `dismissal`: latest `at` wins; ties favor `hidesChannel == true`.
///   - `playlist`: latest `openedAt` wins; `channelName`/`videoCount` fall back if the winner is `nil`.
/// - Tombstones strictly older than a winning live record are dropped.
public enum SyncMerge {
    public static func merge(_ a: SyncSnapshot, _ b: SyncSnapshot) -> SyncSnapshot {
        var tombstones: [TombstoneKey: Double] = [:]
        for records in [a.tombstones, b.tombstones] {
            for t in records {
                let key = TombstoneKey(kind: t.kind, itemId: t.itemId)
                tombstones[key] = max(tombstones[key] ?? -.greatestFiniteMagnitude, t.deletedAt)
            }
        }

        // Resolve one section at a time so its lookup table can be released before building the next.
        func live<T>(_ left: [T], _ right: [T], kind: SyncKind, key: (T) -> String, timestamp: (T) -> Double,
                     combine: (T, T) -> T) -> [T] {
            // Device snapshots arrive sorted. Preserve that order for the final sort and index
            // just the row positions, so duplicate IDs can still be resolved in arrival order.
            let capacity = max(left.count, right.count)
            var positions = Dictionary<String, Int>(minimumCapacity: capacity)
            var rows: [T] = []
            rows.reserveCapacity(capacity)
            for records in [left, right] {
                for item in records {
                    let id = key(item)
                    if let i = positions[id] {
                        rows[i] = combine(rows[i], item)
                    } else {
                        positions[id] = rows.count
                        rows.append(item)
                    }
                }
            }

            if !tombstones.isEmpty {
                rows.removeAll { row in
                    let record = TombstoneKey(kind: kind, itemId: key(row))
                    guard let deletion = tombstones[record] else { return false }
                    guard timestamp(row) > deletion else { return true }
                    tombstones.removeValue(forKey: record)
                    return false
                }
            }
            return rows
        }

        let history = live(a.history, b.history, kind: .history, key: { $0.videoId },
                           timestamp: { $0.changedAt }, combine: mergeHistory)
            .sorted { $0.videoId < $1.videoId }
        let channels = live(a.channels, b.channels, kind: .channel, key: { $0.id },
                            timestamp: { $0.subscribedAt }, combine: mergeChannel)
            .sorted { $0.id < $1.id }
        let dismissals = live(a.dismissals, b.dismissals, kind: .dismissal, key: { $0.videoId },
                              timestamp: { $0.at }, combine: mergeDismissal)
            .sorted { $0.videoId < $1.videoId }
        let playlists = live(a.playlists, b.playlists, kind: .playlist, key: { $0.id },
                             timestamp: { $0.openedAt }, combine: mergePlaylist)
            .sorted { $0.id < $1.id }

        let keptTombstones = tombstones
            .map { SyncTombstone(kind: $0.key.kind, itemId: $0.key.itemId, deletedAt: $0.value) }
            .sorted { ($0.kind, $0.itemId) < ($1.kind, $1.itemId) }

        return SyncSnapshot(
            version: SyncSnapshot.currentVersion,
            exportedAt: max(a.exportedAt, b.exportedAt),
            history: history,
            channels: channels,
            dismissals: dismissals,
            playlists: playlists,
            tombstones: keptTombstones
        )
    }

    /// Normalizes a single snapshot using the exact same rules as `merge`.
    public static func canonical(_ s: SyncSnapshot) -> SyncSnapshot {
        merge(s, SyncSnapshot(exportedAt: s.exportedAt))
    }

    public static func diff(from old: SyncSnapshot, to new: SyncSnapshot) -> SyncChangeSummary {
        SyncDelta(from: canonical(old), to: canonical(new)).summary
    }

    // MARK: Private helpers

    /// Picks `(winner, loser)` deterministically and commutatively.
    private static func order<T>(_ a: T, _ b: T, by isAfter: (T, T) -> Bool) -> (winner: T, loser: T) {
        isAfter(a, b) ? (a, b) : (b, a)
    }

    private static func mergeHistory(_ a: SyncHistoryEntry, _ b: SyncHistoryEntry) -> SyncHistoryEntry {
        let (w, l) = order(a, b) { x, y in
            if x.changedAt != y.changedAt { return x.changedAt > y.changedAt }
            if x.watchedAt != y.watchedAt { return x.watchedAt > y.watchedAt }
            if x.restoredAt != y.restoredAt { return x.restoredAt != nil }
            if x.positionSeconds != y.positionSeconds { return x.positionSeconds > y.positionSeconds }
            if x.title != y.title { return x.title > y.title }
            if x.channelName != y.channelName { return x.channelName > y.channelName }
            if (x.channelId ?? "") != (y.channelId ?? "") { return (x.channelId ?? "") > (y.channelId ?? "") }
            if x.lengthSeconds != y.lengthSeconds { return (x.lengthSeconds ?? -1) > (y.lengthSeconds ?? -1) }
            return (x.publishedAt ?? -.infinity) > (y.publishedAt ?? -.infinity)
        }
        var merged = w
        merged.channelId = w.channelId ?? l.channelId
        merged.lengthSeconds = w.lengthSeconds ?? l.lengthSeconds
        merged.publishedAt = w.publishedAt ?? l.publishedAt
        return merged
    }

    private static func mergeChannel(_ a: SyncChannel, _ b: SyncChannel) -> SyncChannel {
        let (w, l) = order(a, b) { x, y in
            if x.subscribedAt != y.subscribedAt { return x.subscribedAt > y.subscribedAt }
            if x.name != y.name { return x.name > y.name }
            return (x.thumbnailURL ?? "") > (y.thumbnailURL ?? "")
        }
        var merged = w
        merged.thumbnailURL = w.thumbnailURL ?? l.thumbnailURL
        return merged
    }

    private static func mergeDismissal(_ a: SyncDismissal, _ b: SyncDismissal) -> SyncDismissal {
        let (w, _) = order(a, b) { x, y in
            if x.at != y.at { return x.at > y.at }
            if x.hidesChannel != y.hidesChannel { return x.hidesChannel }
            if x.title != y.title { return x.title > y.title }
            if x.channelId == nil || y.channelId == nil { return x.channelId != nil }
            return (x.channelId ?? "") > (y.channelId ?? "")
        }
        return w
    }

    private static func mergePlaylist(_ a: SyncPlaylist, _ b: SyncPlaylist) -> SyncPlaylist {
        let (w, l) = order(a, b) { x, y in
            if x.openedAt != y.openedAt { return x.openedAt > y.openedAt }
            if x.title != y.title { return x.title > y.title }
            if (x.channelName ?? "") != (y.channelName ?? "") { return (x.channelName ?? "") > (y.channelName ?? "") }
            return (x.videoCount ?? -1) > (y.videoCount ?? -1)
        }
        var merged = w
        merged.channelName = w.channelName ?? l.channelName
        merged.videoCount = w.videoCount ?? l.videoCount
        return merged
    }
}

struct TombstoneKey: Hashable {
    let kind: SyncKind
    let itemId: String
}

/// Both inputs have at most one row per key. The same changes drive the preview and the database writes.
struct SyncDelta {
    struct Rows<Value: Equatable, Key: Hashable> {
        let upserts: [Value]
        let removals: [Key]
        var count: Int { upserts.count + removals.count }

        init(_ old: [Value], _ new: [Value], key: (Value) -> Key) {
            var remaining: [Key: Value] = [:]
            remaining.reserveCapacity(old.count)
            for value in old { remaining[key(value)] = value }
            upserts = new.filter { remaining.removeValue(forKey: key($0)) != $0 }
            removals = Array(remaining.keys)
        }
    }

    let history: Rows<SyncHistoryEntry, String>
    let channels: Rows<SyncChannel, String>
    let dismissals: Rows<SyncDismissal, String>
    let playlists: Rows<SyncPlaylist, String>
    let tombstones: Rows<SyncTombstone, TombstoneKey>

    init(from old: SyncSnapshot, to new: SyncSnapshot) {
        history = Rows(old.history, new.history, key: \.videoId)
        channels = Rows(old.channels, new.channels, key: \.id)
        dismissals = Rows(old.dismissals, new.dismissals, key: \.videoId)
        playlists = Rows(old.playlists, new.playlists, key: \.id)
        tombstones = Rows(old.tombstones, new.tombstones) { TombstoneKey(kind: $0.kind, itemId: $0.itemId) }
    }

    var summary: SyncChangeSummary {
        SyncChangeSummary(history: history.count, channels: channels.count, dismissals: dismissals.count,
                          playlists: playlists.count, tombstones: tombstones.count,
                          removals: history.removals.count + channels.removals.count +
                              dismissals.removals.count + playlists.removals.count)
    }
}

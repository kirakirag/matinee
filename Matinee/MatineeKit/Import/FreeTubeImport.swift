import Foundation

public struct ImportReport: Equatable, Sendable {
    public var channels, history, skippedHistory, badLines: Int

    public init(channels: Int, history: Int, skippedHistory: Int, badLines: Int) {
        self.channels = channels
        self.history = history
        self.skippedHistory = skippedHistory
        self.badLines = badLines
    }
}

/// One-time import of FreeTube's subscriptions (`profiles.db`) and watch history (`history.db`).
public enum FreeTubeImport {
    public static func run(profiles: Data, history: Data, into store: Store) throws -> ImportReport {
        let now = Date()
        let p = NeDB.load(profiles)
        let h = NeDB.load(history)
        var report = ImportReport(channels: 0, history: 0, skippedHistory: 0, badLines: p.badLines + h.badLines)

        var channels: [String: Channel] = [:]
        let all = p.records.first { $0["_id"] as? String == "allChannels" }
        for sub in all?["subscriptions"] as? [[String: Any]] ?? [] {
            guard let id = sub["id"] as? String, ChannelID.isValid(id) else { continue }
            channels[id] = Channel(id: id, name: sub["name"] as? String ?? id,
                                   thumbnailURL: (sub["thumbnail"] as? String).flatMap(URL.init(string:)), subscribedAt: now)
        }

        var entries: [String: HistoryEntry] = [:]
        var undated: Set<String> = []
        for r in h.records {
            guard let videoId = r["videoId"] as? String, VideoID.isValid(videoId) else {
                report.skippedHistory += 1
                continue
            }
            // Only plausible lengths (a huge value would trap in Int(); a negative one would break the clamp).
            let length = number(r["lengthSeconds"]).flatMap { $0 >= 1 && $0 < 1_000_000 ? Int($0) : nil }
            var position = number(r["watchProgress"]).flatMap { (0..<1_000_000).contains($0) ? $0 : nil } ?? 0
            if let length { position = min(position, Double(length)) }
            let watched = date(r["timeWatched"])
            if let previous = entries[videoId], !undated.contains(videoId),
               watched == nil || previous.watchedAt >= (watched ?? .distantPast) { continue }
            if watched == nil { undated.insert(videoId) } else { undated.remove(videoId) }
            entries[videoId] = HistoryEntry(
                videoId: videoId, title: r["title"] as? String ?? "Untitled",
                channelId: (r["authorId"] as? String).flatMap { ChannelID.isValid($0) ? $0 : nil },
                channelName: r["author"] as? String ?? "", lengthSeconds: length,
                publishedAt: date(r["published"]), watchedAt: watched ?? now, positionSeconds: position)
        }

        let saved = try store.importFreeTube(channels: Array(channels.values), history: Array(entries.values), undated: undated)
        report.channels = saved.channels
        report.history = saved.history
        report.skippedHistory += entries.count - saved.history
        return report
    }

    private static func date(_ value: Any?) -> Date? {
        guard let ms = number(value), (0..<253_402_300_800_000).contains(ms) else { return nil }
        return Date(timeIntervalSince1970: ms / 1_000)
    }

    /// A JSON number (not a bool, not a string).
    private static func number(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }
}

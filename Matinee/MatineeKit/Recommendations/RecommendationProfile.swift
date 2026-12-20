import Foundation

/// One device-local view of Matinee history and Takeout, with the most recent watch per video.
public struct RecommendationProfile: Sendable {
    static let window = 100
    public static let empty = RecommendationProfile(watched: [], recent: [])

    public let watched: Set<String>
    public let recent: [HistoryEntry]
    public let seeds: [String]
    public let titles: [(id: String, title: String)]
    public let channelWatches: [String: Int]

    /// `recent` is newest first, with local watches first for ties so playback progress survives.
    init(watched: Set<String>, recent: [HistoryEntry]) {
        self.watched = watched
        var seen = Set<String>()
        let window = recent.filter { seen.insert($0.videoId).inserted }.prefix(Self.window)
        self.recent = Array(window.prefix(50))
        titles = window.prefix(20).map { ($0.videoId, $0.title) }
        seeds = titles.map(\.id)
        channelWatches = window.compactMap(\.channelId).reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    /// Include candidates beyond the current top results. A title match can lift any of them.
    public func candidates(in lists: [String: [ListedEntry]]) -> [(id: String, title: String)] {
        var seen = Set<String>()
        return seeds.flatMap { lists[$0] ?? [] }.compactMap { entry in
            guard entry.kind == .video, entry.hasValidID, !watched.contains(entry.id),
                  seen.insert(entry.id).inserted else { return nil }
            return (entry.id, entry.title)
        }
    }

    public func rank(lists: [String: [ListedEntry]], subscribed: Set<String>, dismissals: [Dismissal],
                     affinity: [String: Double], e5Affinity: [String: Double]?, judgedOrder: [String]) -> [ListedEntry] {
        let order = Recommender.rank(
            seeds: seeds.compactMap { id in lists[id].map { (id, $0) } },
            watched: watched, subscribed: subscribed, affinity: e5Affinity ?? affinity,
            affinityWeight: e5Affinity == nil ? Recommender.affinityWeight : Recommender.e5AffinityWeight,
            channelWatches: channelWatches,
            hiddenVideos: Set(dismissals.map(\.videoId)),
            hiddenChannels: Set(dismissals.filter(\.hidesChannel).compactMap(\.channelId))
        )
        guard e5Affinity != nil, !judgedOrder.isEmpty else { return order }
        // Dismissals may have removed some of the videos since the judge ran.
        let byId = Dictionary(uniqueKeysWithValues: order.map { ($0.id, $0) })
        let placed = Set(judgedOrder)
        return judgedOrder.compactMap { byId[$0] } + order.filter { !placed.contains($0.id) }
    }
}

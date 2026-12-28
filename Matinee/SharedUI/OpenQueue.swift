import Foundation
import MatineeKit

/// The queue a player is going through, if any, and whose it is.
struct OpenQueue {
    private var queue: PlayQueue<PlaybackItem>?
    /// The playlist the queue came from, shown beside "n of N".
    private(set) var title: String?
    /// New with every video or queue opened, so a page that started an earlier queue can't extend the current one.
    private(set) var token = 0

    var isOpen: Bool { queue != nil }
    /// Position in the queue and its length, nil without one.
    var info: (position: Int, count: Int)? { queue.map { ($0.position, $0.count) } }
    var upcoming: PlaybackItem? { var q = queue; return q?.next() }
    var hasNext: Bool { upcoming != nil }
    var hasPrevious: Bool { (queue?.position ?? 0) > 0 }

    /// True while the queue `token` came from is still the player's, so its source should keep loading.
    func isCurrent(_ token: Int) -> Bool { token == self.token && isOpen }

    /// For a video opened alone, or none.
    mutating func clear() {
        token += 1
        queue = nil
        title = nil
    }

    /// Queues `items` and returns the one to play; nil, with the old queue kept, when there are none.
    mutating func open(_ items: [PlaybackItem], start: Int, title: String?) -> PlaybackItem? {
        token += 1
        let new = PlayQueue(items, start: start)
        guard let first = new.current else { return nil }
        queue = new
        self.title = title
        return first
    }

    /// Adds items to the end of the queue `token` came from; ignored once another video or queue was opened.
    mutating func append(_ items: [PlaybackItem], token: Int) {
        guard isCurrent(token), !items.isEmpty else { return }
        queue?.append(contentsOf: items)
    }

    mutating func next() -> PlaybackItem? { queue?.next() }
    mutating func previous() -> PlaybackItem? { queue?.previous() }
}

extension PlaybackItem {
    /// Settings' "Default quality": 0 is Best.
    static var defaultMaxHeight: Int? {
        let h = UserDefaults.standard.integer(forKey: "defaultQuality")
        return h > 0 ? h : nil
    }

    /// Where to resume, given the video's history: past 10 s, unless the video was nearly over.
    func resumePosition(_ entry: HistoryEntry?) -> Double {
        guard let entry, entry.positionSeconds > 10 else { return 0 }
        if let length = lengthSeconds ?? entry.lengthSeconds, entry.positionSeconds >= Double(length) - 15 { return 0 }
        return entry.positionSeconds
    }

    /// The history entry for having played it up to `position`; `duration` is the player's, for a length not known before.
    func watched(to position: Double, of duration: Double?) -> HistoryEntry {
        HistoryEntry(videoId: videoId, title: title, channelId: channelId, channelName: channelName,
                     lengthSeconds: lengthSeconds ?? duration.map { Int($0) }, publishedAt: publishedAt, watchedAt: .now,
                     positionSeconds: position)
    }
}

extension HistoryEntry {
    var isFinished: Bool { DownloadCache.isFinished(position: positionSeconds, length: lengthSeconds) }
}

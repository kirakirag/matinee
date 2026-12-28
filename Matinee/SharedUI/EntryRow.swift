import Foundation
import MatineeKit

/// DeArrow's title and thumbnail for a video, where Settings allow them.
struct DeArrowDisplay {
    private let titles = isOn("dearrowTitles"), thumbnails = isOn("dearrowThumbnails")

    private static func isOn(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    func title(_ branding: Branding?, or own: String) -> String { (titles ? branding?.title : nil) ?? own }

    /// Nil shows the placeholder: never YouTube's own thumbnail.
    func thumbnail(_ branding: Branding?, videoId: String) -> URL? {
        thumbnails ? branding?.thumbnailTime.flatMap { DeArrow.thumbnailURL(videoId: videoId, time: $0) } : nil
    }
}

/// A listing's entry as Search, For You and playlists show it.
struct EntryRow: Identifiable, Equatable {
    let entry: ListedEntry
    let title: String
    /// DeArrow's thumbnail for a video, a channel's avatar, else nil (the placeholder).
    let thumbnail: URL?
    /// Watched fraction (0...1) when the video is in history.
    let progress: Double?
    let subscribed: Bool
    var id: String { entry.id }

    static func make(_ entries: [ListedEntry], branding: [String: Branding], progress: [String: Double] = [:],
                     isSubscribed: (String) -> Bool = { _ in false }) -> [EntryRow] {
        let display = DeArrowDisplay()
        return entries.map { e in
            let b = e.kind == .video ? branding[e.id] : nil
            return EntryRow(entry: e, title: display.title(b, or: e.title),
                            thumbnail: e.kind == .channel ? e.thumbnail : display.thumbnail(b, videoId: e.id),
                            progress: e.kind == .video ? progress[e.id] : nil,
                            subscribed: e.kind == .channel && isSubscribed(e.id))
        }
    }
}

extension Store {
    /// Watched fractions by video, read off the main thread; empty when they can't be read.
    func watched() async -> [String: Double] { await Task.detached { (try? self.progress()) ?? [:] }.value }
}

extension PlaybackFailure {
    /// `what` failed and why: the worker's own words, unless it's the network.
    static func describe(_ error: any Error, as what: String) -> String {
        let failure = classify(error)
        if failure != .network, failure != .timedOut, case .failed(let message)? = error as? WorkerError {
            return "\(what): \(message.prefix(200))"
        }
        return "\(what): \(failure.message)"
    }
}

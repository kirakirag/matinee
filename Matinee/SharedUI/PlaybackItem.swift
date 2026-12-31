import Foundation
import MatineeKit

/// A video to play or save, with what its list showed.
struct PlaybackItem: Equatable, Identifiable {
    let videoId: String
    /// The original title, which history keeps. Empty for a pasted link until the resolve fills it in, with the channel
    /// and length.
    var title = ""
    var channelName = ""
    var channelId: String?
    var lengthSeconds: Int?
    var publishedAt: Date?
    /// What the list showed (e.g. DeArrow's), for the player and Now Playing only.
    var displayTitle: String?
    var thumbnailURL: URL?
    /// Where to start (a pasted link's `t=`), instead of the history's resume position.
    var startAt: Double?
    /// A download of only the sound: plays that instead of streaming the video.
    var soundOnly = false

    var id: String { videoId }
    var shownTitle: String { displayTitle ?? title }
    /// The channel's ID when it can be opened, and its name when known.
    var channel: (id: String, name: String?)? {
        guard let channelId, ChannelID.isValid(channelId) else { return nil }
        return (channelId, channelName.isEmpty ? nil : channelName)
    }
}

extension ListedEntry {
    var item: PlaybackItem {
        PlaybackItem(videoId: id, title: title, channelName: channel ?? "", channelId: channelId, lengthSeconds: duration)
    }
}

extension EntryRow {
    var item: PlaybackItem {
        var item = entry.item
        item.displayTitle = title
        item.thumbnailURL = thumbnail
        return item
    }
}

extension FeedRow {
    var item: PlaybackItem {
        PlaybackItem(videoId: video.videoId, title: video.title, channelName: video.channelName, channelId: video.channelId,
                     publishedAt: video.publishedAt, displayTitle: title, thumbnailURL: thumbnail)
    }
}

extension HistoryItem {
    var item: PlaybackItem {
        PlaybackItem(videoId: entry.videoId, title: entry.title, channelName: entry.channelName, channelId: entry.channelId,
                     lengthSeconds: entry.lengthSeconds, publishedAt: entry.publishedAt, displayTitle: title, thumbnailURL: thumbnail)
    }
}

extension Download {
    var item: PlaybackItem {
        PlaybackItem(videoId: videoId, title: title, channelName: channelName, channelId: channelId, lengthSeconds: lengthSeconds,
                     soundOnly: soundOnly)
    }

    var shownTitle: String { title.isEmpty ? videoId : title }

    init(_ item: PlaybackItem, soundOnly: Bool = false) {
        self.init(videoId: item.videoId, title: item.title, channelName: item.channelName, channelId: item.channelId,
                  lengthSeconds: item.lengthSeconds, state: .queued, bytes: nil, addedAt: .now, soundOnly: soundOnly)
    }
}

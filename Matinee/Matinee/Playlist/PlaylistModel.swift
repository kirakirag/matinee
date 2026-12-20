import MatineeKit

typealias PlaylistModel = PlaylistLoader<PlaybackController>

extension PlaybackController: PlaylistPlayer {
    static func playlistItem(_ row: PlaylistRow) -> Item {
        let e = row.entry
        return .init(videoId: e.id, title: e.title, channelName: e.channel ?? "", channelId: e.channelId,
                     lengthSeconds: e.duration, publishedAt: nil, displayTitle: row.title, thumbnailURL: row.thumbnail)
    }
}

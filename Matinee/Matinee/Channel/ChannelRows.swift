import Foundation
import MatineeKit

struct ChannelRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case video(FeedVideo, title: String, thumbnail: URL?, progress: Double?)
        /// Opens the channel's uploads playlist: RSS has only the latest 15 videos.
        case allVideos(playlistId: String)
        /// Separates the latest videos from the playlists; not selectable.
        case divider
        case playlist(ListedEntry)
    }

    let kind: Kind
    let id: String

    var isSelectable: Bool { kind != .divider }
}

extension ChannelModel {
    /// The Mac table interleaves videos, the uploads link, a divider and playlists.
    var rows: [ChannelRow] {
        var result = videoRows.map {
            ChannelRow(kind: .video($0.video, title: $0.title, thumbnail: $0.thumbnail, progress: $0.progress), id: $0.id)
        }
        if !result.isEmpty, let uploadsPlaylistId {
            result.append(ChannelRow(kind: .allVideos(playlistId: uploadsPlaylistId), id: "all-videos"))
        }
        if !playlists.isEmpty {
            result.append(ChannelRow(kind: .divider, id: "divider"))
            result += playlists.map { ChannelRow(kind: .playlist($0), id: $0.id) }
        }
        return result
    }

    var queueItems: [PlaybackController.Item] {
        videoRows.map { row in
            let video = row.video
            return .init(videoId: video.videoId, title: video.title, channelName: video.channelName,
                         channelId: video.channelId, lengthSeconds: nil, publishedAt: video.publishedAt,
                         displayTitle: row.title, thumbnailURL: row.thumbnail)
        }
    }
}

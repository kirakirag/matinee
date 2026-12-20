import MatineeKit
import SwiftUI

/// Compact horizontal video row used in Search, History, Channel, and Playlist lists.
struct VideoRowView: View {
    let videoId: String
    let title: String
    let channelName: String?
    let channelId: String?
    let thumbnailURL: URL?
    var durationSeconds: Int? = nil
    var metadata: String? = nil
    var publishedAt: Date? = nil
    var progress: Double? = nil
    var thumbnailWidth: CGFloat = 132

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                ThumbnailView(videoId: videoId, url: thumbnailURL, channelId: channelId)
                if let progress, progress > 0.01 {
                    GeometryReader { g in
                        VStack {
                            Spacer()
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.black.opacity(0.45))
                                Rectangle().fill(Color.accentColor)
                                    .frame(width: g.size.width * min(max(progress, 0), 1))
                            }
                            .frame(height: 3)
                        }
                    }
                    .clipShape(.rect(cornerRadius: 8))
                }
                if let durationSeconds, durationSeconds > 0 {
                    Text(Formatters.duration(durationSeconds))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.white)
                        .padding(5)
                }
            }
            .frame(width: thumbnailWidth)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                if let channelName, !channelName.isEmpty {
                    Text(channelName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let metadata, !metadata.isEmpty {
                    Text(metadata)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                } else if let publishedAt {
                    Text(publishedAt, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// Stacked card layout used for the Subscriptions video feed on wide screens (iPad / landscape).
struct VideoCardView: View {
    let videoId: String
    let title: String
    let channelName: String
    let channelId: String?
    let thumbnailURL: URL?
    var publishedAt: Date? = nil
    var views: Int? = nil
    var progress: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottom) {
                ThumbnailView(videoId: videoId, url: thumbnailURL, channelId: channelId, maxPixelSize: 640, cornerRadius: 10)
                if let progress, progress > 0.01 {
                    GeometryReader { g in
                        VStack {
                            Spacer()
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.black.opacity(0.45))
                                Rectangle().fill(Color.accentColor)
                                    .frame(width: g.size.width * min(max(progress, 0), 1))
                            }
                            .frame(height: 3)
                        }
                    }
                    .clipShape(.rect(cornerRadius: 10))
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                HStack(spacing: 4) {
                    Text(channelName)
                        .lineLimit(1)
                    if let publishedAt {
                        Text("·")
                        Text(publishedAt, format: .relative(presentation: .named))
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

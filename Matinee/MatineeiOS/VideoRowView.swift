import MatineeKit
import SwiftUI

/// A video in a list or grid: a tap plays it, touching it down resolves it ahead.
struct VideoButton<Content: View>: View {
    @Environment(AppState.self) private var app
    let item: PlaybackItem
    /// Instead of playing just this video, e.g. to start a queue from it.
    var play: (() -> Void)?
    @ViewBuilder let content: Content

    var body: some View {
        Button { if let play { play() } else { app.player.open(item) } } label: { content }
            .buttonStyle(PrefetchButtonStyle { app.prefetch(item.videoId) })
    }
}

/// A video's long-press menu: its channel (with a `path` to open it on), downloading, `extra`, sharing.
struct VideoMenu<Extra: View>: View {
    let app: AppState
    let item: PlaybackItem
    var path: Binding<[SubscriptionDestination]>?
    /// Offers the download at several qualities.
    var qualities = false
    @ViewBuilder let extra: Extra

    var body: some View {
        if let path, let channel = item.channel {
            Button("Open Channel", systemImage: "person.circle") {
                path.wrappedValue.append(.channel(.id(channel.id), name: channel.name))
            }
        }
        if qualities {
            Menu("Download", systemImage: "arrow.down.circle") {
                Button("Best") { app.downloads.save(item) }
                ForEach([1080, 720, 480], id: \.self) { height in
                    Button("\(height)p") { app.downloads.save(item, maxHeight: height) }
                }
            }
        } else {
            Button("Download", systemImage: "arrow.down.circle") { app.downloads.save(item) }
        }
        extra
        if let url = YouTubeURL.watchURL(videoId: item.videoId) {
            ShareLink(item: url) { Label("Share Link", systemImage: "square.and.arrow.up") }
        }
    }
}

extension VideoMenu where Extra == EmptyView {
    init(app: AppState, item: PlaybackItem, path: Binding<[SubscriptionDestination]>? = nil, qualities: Bool = false) {
        self.init(app: app, item: item, path: path, qualities: qualities) {}
    }
}

/// The spinner at the end of a list that is still loading.
struct LoadingRow: View {
    var body: some View {
        ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
    }
}

/// A page that couldn't load, with a way to try again.
struct RetryPage: View {
    let title: String
    let message: String
    let retry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { Task { await retry() } }
        }
    }
}

struct SettingsButton: ToolbarContent {
    @Environment(AppState.self) private var app

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button { app.showSettings = true } label: { Image(systemName: "gearshape") }.accessibilityLabel("Settings")
        }
    }
}

extension View {
    func subscriptionDestinations(path: Binding<[SubscriptionDestination]>) -> some View {
        navigationDestination(for: SubscriptionDestination.self) { SubscriptionDestinationView(destination: $0, path: path) }
    }

    /// A short message floating above the tab bar, with an Undo button when there's something to undo.
    func banner(_ text: String?, undo: (() -> Void)? = nil) -> some View {
        overlay(alignment: .bottom) {
            if let text {
                HStack(spacing: 12) {
                    Text(text).font(.subheadline)
                    if let undo { Button("Undo", action: undo).font(.subheadline.weight(.semibold)) }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }
}

/// How much of a video was watched, along the bottom of its thumbnail.
private struct WatchedBar: View {
    let progress: Double?
    let cornerRadius: CGFloat

    var body: some View {
        if let progress, progress > 0.01 {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.black.opacity(0.45))
                    Rectangle().fill(Color.accentColor)
                        .frame(width: g.size.width * min(max(progress, 0), 1))
                }
                .frame(height: 3)
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
            .clipShape(.rect(cornerRadius: cornerRadius))
        }
    }
}

/// Compact horizontal video row used in Search, History, Channel, and Playlist lists.
struct VideoRowView: View {
    let item: PlaybackItem
    var showsChannel = true
    var metadata: String? = nil
    var date: Date? = nil
    var progress: Double? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                Thumbnail(videoId: item.videoId, url: item.thumbnailURL, channelId: item.channelId)
                WatchedBar(progress: progress, cornerRadius: 8)
                if let seconds = item.lengthSeconds, seconds > 0 {
                    Text(Formatters.duration(seconds))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.white)
                        .padding(5)
                }
            }
            .frame(width: 132)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.shownTitle)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Group {
                    if showsChannel, !item.channelName.isEmpty { Text(item.channelName).foregroundStyle(.secondary) }
                    if let metadata, !metadata.isEmpty {
                        Text(metadata).foregroundStyle(.tertiary)
                    } else if let date {
                        Text(date, format: .relative(presentation: .named)).foregroundStyle(.tertiary)
                    }
                }
                .font(.caption)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// Stacked card layout used for the Subscriptions video feed on wide screens (iPad / landscape).
struct VideoCardView: View {
    let item: PlaybackItem
    var progress: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottom) {
                Thumbnail(videoId: item.videoId, url: item.thumbnailURL, channelId: item.channelId, maxPixelSize: 640, cornerRadius: 10)
                WatchedBar(progress: progress, cornerRadius: 10)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.shownTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    Text(item.channelName)
                    if let date = item.publishedAt {
                        Text("·")
                        Text(date, format: .relative(presentation: .named))
                    }
                }
                .lineLimit(1)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

/// The feed and For You: cards in a grid on wide screens, rows elsewhere.
struct VideoCollection<Row: Identifiable, Content: View>: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    let rows: [Row]
    let refresh: () async -> Void
    @ViewBuilder let content: (_ row: Row, _ card: Bool) -> Content

    var body: some View {
        if sizeClass == .regular {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 290, maximum: 420), spacing: 18)], spacing: 22) {
                    ForEach(rows) { content($0, true) }
                }
                .padding()
            }
            .refreshable { await refresh() }
        } else {
            List(rows) { content($0, false) }
                .listStyle(.plain)
                .refreshable { await refresh() }
        }
    }
}

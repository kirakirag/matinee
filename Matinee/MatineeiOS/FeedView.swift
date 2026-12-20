import MatineeKit
import SwiftUI

enum SubscriptionDestination: Hashable {
    case channel(ChannelRef, name: String?)
    case playlist(String, title: String?)
}

struct SubscriptionsView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case videos = "Videos"
        case channels = "Channels"
        var id: String { rawValue }
    }

    @Bindable var model: FeedModel
    @Bindable var subscriptions: Subscriptions
    @Binding var path: [SubscriptionDestination]
    let onOpenVideo: (FeedRow) -> Void
    let onOpenSettings: () -> Void

    @Environment(AppState.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var mode: Mode = .videos
    @State private var didPrefetchTop = false

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                switch mode {
                case .videos:
                    videosContent
                case .channels:
                    channelsContent
                }
            }
            .navigationTitle("Subscriptions")
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("View", selection: $mode) {
                        ForEach(Mode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 210)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .navigationDestination(for: SubscriptionDestination.self) { dest in
                SubscriptionDestinationView(destination: dest, path: $path)
            }
            .task {
                async let subs: Void = subscriptions.load()
                async let feed: Void = model.load()
                _ = await (subs, feed)
                if !didPrefetchTop, let top = model.rows.first {
                    didPrefetchTop = true
                    app.prefetch(top.video.videoId)
                }
            }
        }
    }

    /// An empty or loading state that can still be pulled down to refresh.
    private func pullable(_ content: some View) -> some View {
        ScrollView {
            content.containerRelativeFrame(.vertical)
        }
        .refreshable {
            await subscriptions.load()
            await model.refresh()
        }
    }

    @ViewBuilder
    private var videosContent: some View {
        if subscriptions.isLoaded && subscriptions.channels.isEmpty {
            pullable(ContentUnavailableView(
                "No subscriptions",
                systemImage: "play.square.stack",
                description: Text("Find a channel in Search to subscribe.")
            ))
        } else if model.rows.isEmpty {
            if model.isRefreshing || !model.isLoaded {
                pullable(ProgressView("Loading feed…"))
            } else if let failed = model.lastResult?.failed, !failed.isEmpty {
                ContentUnavailableView {
                    Label("Couldn't refresh feed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("Check your connection and try again.")
                } actions: {
                    Button("Try Again") { Task { await model.refresh() } }
                }
            } else {
                pullable(ContentUnavailableView(
                    "No videos yet",
                    systemImage: "play.rectangle",
                    description: Text("Pull down to refresh.")
                ))
            }
        } else if sizeClass == .regular {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 290, maximum: 420), spacing: 18)], spacing: 22) {
                    ForEach(model.rows) { row in
                        Button { onOpenVideo(row) } label: {
                            VideoCardView(
                                videoId: row.video.videoId,
                                title: row.title,
                                channelName: row.video.channelName,
                                channelId: row.video.channelId,
                                thumbnailURL: row.thumbnail,
                                publishedAt: row.video.publishedAt,
                                views: row.video.views,
                                progress: row.progress
                            )
                        }
                        .buttonStyle(PrefetchButtonStyle { app.prefetch(row.video.videoId) })
                        .contextMenu { videoContextMenu(row) }
                    }
                }
                .padding()
            }
            .refreshable { await model.refresh() }
        } else {
            List(model.rows) { row in
                Button { onOpenVideo(row) } label: {
                    VideoRowView(
                        videoId: row.video.videoId,
                        title: row.title,
                        channelName: row.video.channelName,
                        channelId: row.video.channelId,
                        thumbnailURL: row.thumbnail,
                        publishedAt: row.video.publishedAt,
                        progress: row.progress
                    )
                }
                .buttonStyle(PrefetchButtonStyle { app.prefetch(row.video.videoId) })
                .contextMenu { videoContextMenu(row) }
            }
            .listStyle(.plain)
            .refreshable { await model.refresh() }
        }
    }

    @ViewBuilder
    private var channelsContent: some View {
        if subscriptions.isLoaded && subscriptions.channels.isEmpty {
            ContentUnavailableView(
                "No subscriptions",
                systemImage: "person.2",
                description: Text("Find a channel in Search to subscribe.")
            )
        } else {
            List {
                ForEach(subscriptions.channels) { channel in
                    Button {
                        path.append(.channel(.id(channel.id), name: channel.name))
                    } label: {
                        HStack(spacing: 12) {
                            ChannelAvatarView(url: channel.thumbnailURL, name: channel.name, size: 40)
                            Text(channel.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        Button("Unsubscribe", role: .destructive) {
                            subscriptions.unsubscribe(id: channel.id)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .refreshable { await subscriptions.load() }
        }
    }

    @ViewBuilder
    private func videoContextMenu(_ row: FeedRow) -> some View {
        Button {
            path.append(.channel(.id(row.video.channelId), name: row.video.channelName))
        } label: {
            Label("Open Channel", systemImage: "person.circle")
        }
        Menu {
            Button("Best") {
                app.downloads.save(videoId: row.video.videoId, title: row.video.title,
                                   channelName: row.video.channelName, channelId: row.video.channelId, lengthSeconds: nil)
            }
            ForEach([1080, 720, 480], id: \.self) { h in
                Button("\(h)p") {
                    app.downloads.save(videoId: row.video.videoId, title: row.video.title,
                                       channelName: row.video.channelName, channelId: row.video.channelId,
                                       lengthSeconds: nil, maxHeight: h)
                }
            }
        } label: {
            Label("Download", systemImage: "arrow.down.circle")
        }
        if let url = YouTubeURL.watchURL(videoId: row.video.videoId) {
            ShareLink(item: url) {
                Label("Share Link", systemImage: "square.and.arrow.up")
            }
        }
    }
}

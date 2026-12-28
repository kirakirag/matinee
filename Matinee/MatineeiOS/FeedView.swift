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

    @Environment(AppState.self) private var app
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
                SettingsButton()
            }
            .subscriptionDestinations(path: $path)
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
                RetryPage(title: "Couldn't refresh feed", message: "Check your connection and try again.") { await model.refresh() }
            } else {
                pullable(ContentUnavailableView(
                    "No videos yet",
                    systemImage: "play.rectangle",
                    description: Text("Pull down to refresh.")
                ))
            }
        } else {
            VideoCollection(rows: model.rows, refresh: { await model.refresh() }) { row, card in
                VideoButton(item: row.item) {
                    if card {
                        VideoCardView(item: row.item, progress: row.progress)
                    } else {
                        VideoRowView(item: row.item, date: row.video.publishedAt, progress: row.progress)
                    }
                }
                .contextMenu { VideoMenu(app: app, item: row.item, path: $path, qualities: true) }
            }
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
                            Avatar(url: channel.thumbnailURL, name: channel.name, size: 40)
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
}

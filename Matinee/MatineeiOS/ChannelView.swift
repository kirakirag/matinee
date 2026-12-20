import MatineeKit
import SwiftUI

private extension ChannelModel {
    var queueItems: [PlayerController.Item] {
        videoRows.map { row in
            .init(
                videoId: row.video.videoId,
                title: row.video.title,
                channelName: row.video.channelName,
                channelId: row.video.channelId,
                lengthSeconds: nil,
                publishedAt: row.video.publishedAt,
                displayTitle: row.title,
                thumbnailURL: row.thumbnail
            )
        }
    }
}

struct ChannelRouteView: View {
    @Environment(AppState.self) private var app
    let ref: ChannelRef
    let name: String?
    var avatarURL: URL? = nil
    let onOpenPlaylist: (String, String?) -> Void

    @State private var model: ChannelModel?

    var body: some View {
        Group {
            if let model {
                ChannelView(model: model, onOpenPlaylist: onOpenPlaylist)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            if model == nil {
                let resolvedAvatar = avatarURL ?? {
                    if case .id(let id) = ref { return ChannelAvatars.shared.urls[id] }
                    return nil
                }()
                let m = ChannelModel(
                    store: app.store,
                    worker: app.worker,
                    dearrow: app.dearrow,
                    ref: ref,
                    name: name,
                    avatarURL: resolvedAvatar
                )
                model = m
            }
            model?.load()
        }
        .onDisappear { model?.cancel() }
    }
}

struct ChannelView: View {
    @Environment(AppState.self) private var app
    @Bindable var model: ChannelModel
    let onOpenPlaylist: (String, String?) -> Void

    private var isSubscribed: Bool {
        app.subscriptions.contains(model.channelId)
    }

    var body: some View {
        List {
            if model.notFound {
                ContentUnavailableView(
                    "Channel not found",
                    systemImage: "person.slash",
                    description: Text("This channel couldn't be loaded.")
                )
                .listRowSeparator(.hidden)
            } else {
                Section("Latest videos") {
                    if model.isLoadingVideos && model.videoRows.isEmpty {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                        .listRowSeparator(.hidden)
                    } else if let error = model.videosError, model.videoRows.isEmpty {
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(model.videoRows.enumerated()), id: \.element.id) { index, row in
                            Button {
                                app.player.open(model.queueItems, start: index, title: model.name)
                            } label: {
                                VideoRowView(
                                    videoId: row.video.videoId,
                                    title: row.title,
                                    channelName: nil,
                                    channelId: row.video.channelId,
                                    thumbnailURL: row.thumbnail,
                                    publishedAt: row.video.publishedAt,
                                    progress: row.progress
                                )
                            }
                            .buttonStyle(PrefetchButtonStyle { app.prefetch(row.video.videoId) })
                            .contextMenu {
                                Button {
                                    app.downloads.save(videoId: row.video.videoId, title: row.video.title,
                                                       channelName: row.video.channelName, channelId: row.video.channelId,
                                                       lengthSeconds: nil)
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

                        if let uploadsId = model.uploadsPlaylistId, !model.videoRows.isEmpty {
                            Button {
                                onOpenPlaylist(uploadsId, model.name.map { "\($0) — All Videos" } ?? "All Videos")
                            } label: {
                                Label("All videos", systemImage: "list.bullet")
                                    .font(.subheadline.weight(.medium))
                            }
                        }
                    }
                }

                if !model.playlists.isEmpty || model.isLoadingPlaylists || model.playlistsError != nil {
                    Section("Playlists") {
                        ForEach(model.playlists) { playlist in
                            Button {
                                onOpenPlaylist(playlist.id, playlist.title)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "list.bullet.rectangle")
                                        .font(.title3)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 36, height: 36)
                                        .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 6))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(playlist.title)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                        if let count = playlist.count {
                                            Text(Formatters.count(count, singular: "video", plural: "videos"))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onAppear {
                                if playlist.id == model.playlists.last?.id {
                                    model.loadMorePlaylists()
                                }
                            }
                        }

                        if model.isLoadingPlaylists {
                            HStack {
                                Spacer()
                                ProgressView()
                                Spacer()
                            }
                            .listRowSeparator(.hidden)
                        } else if let error = model.playlistsError {
                            Text(error)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(model.name ?? "Channel")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let id = model.channelId, ChannelID.isValid(id) {
                    if isSubscribed {
                        Button("Subscribed") {
                            app.subscriptions.toggle(id, name: model.name, thumbnail: model.avatarURL)
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button("Subscribe") {
                            app.subscriptions.toggle(id, name: model.name, thumbnail: model.avatarURL)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .refreshable {
            await model.refresh()
        }
    }
}

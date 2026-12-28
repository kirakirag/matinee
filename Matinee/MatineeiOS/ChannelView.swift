import MatineeKit
import SwiftUI

struct ChannelRouteView: View {
    @Environment(AppState.self) private var app
    let ref: ChannelRef
    let name: String?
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
                let avatar: URL? = if case .id(let id) = ref { ChannelAvatars.shared.urls[id] } else { nil }
                model = ChannelModel(store: app.store, worker: app.worker, dearrow: app.dearrow, ref: ref, name: name, avatarURL: avatar)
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
                        LoadingRow()
                    } else if let error = model.videosError, model.videoRows.isEmpty {
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(model.videoRows.enumerated()), id: \.element.id) { index, row in
                            VideoButton(item: row.item, play: { app.player.open(model.videoRows.map(\.item), start: index, title: model.name) }) {
                                VideoRowView(item: row.item, showsChannel: false, date: row.video.publishedAt, progress: row.progress)
                            }
                            .contextMenu { VideoMenu(app: app, item: row.item) }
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
                            LoadingRow()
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

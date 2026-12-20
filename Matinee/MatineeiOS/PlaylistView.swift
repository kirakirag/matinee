import MatineeKit
import SwiftUI

typealias PlaylistModel = PlaylistLoader<PlayerController>

extension PlayerController: PlaylistPlayer {
    static func playlistItem(_ row: PlaylistRow) -> Item {
        let e = row.entry
        return .init(videoId: e.id, title: e.title, channelName: e.channel ?? "", channelId: e.channelId,
                     lengthSeconds: e.duration, publishedAt: nil, displayTitle: row.title, thumbnailURL: row.thumbnail)
    }
}

struct PlaylistRouteView: View {
    @Environment(AppState.self) private var app
    let id: String
    let title: String?

    @State private var model: PlaylistModel?

    var body: some View {
        Group {
            if let model {
                PlaylistView(model: model)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            if model == nil {
                model = PlaylistModel(store: app.store, worker: app.worker, dearrow: app.dearrow, id: id, title: title)
            }
            model?.load()
        }
        .onDisappear { model?.cancel() }
    }
}

struct PlaylistView: View {
    @Environment(AppState.self) private var app
    @Bindable var model: PlaylistModel

    var body: some View {
        Group {
            if model.isLoading && model.rows.isEmpty {
                ProgressView("Loading playlist…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.error, model.rows.isEmpty {
                ContentUnavailableView {
                    Label("Couldn't load playlist", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await model.refresh() } }
                }
            } else if model.rows.isEmpty {
                ContentUnavailableView("Empty playlist", systemImage: "list.bullet.rectangle")
            } else {
                List {
                    ForEach(model.rows) { row in
                        Button {
                            model.play(from: row.entry.id, in: app.player)
                        } label: {
                            VideoRowView(
                                videoId: row.entry.id,
                                title: row.title,
                                channelName: row.entry.channel,
                                channelId: row.entry.channelId,
                                thumbnailURL: row.thumbnail,
                                durationSeconds: row.entry.duration,
                                progress: row.progress
                            )
                        }
                        .buttonStyle(PrefetchButtonStyle { app.prefetch(row.entry.id) })
                        .contextMenu {
                            Button {
                                app.downloads.save(videoId: row.entry.id, title: row.entry.title,
                                                   channelName: row.entry.channel ?? "", channelId: row.entry.channelId,
                                                   lengthSeconds: row.entry.duration)
                            } label: {
                                Label("Download", systemImage: "arrow.down.circle")
                            }
                            if let url = YouTubeURL.watchURL(videoId: row.entry.id) {
                                ShareLink(item: url) {
                                    Label("Share Link", systemImage: "square.and.arrow.up")
                                }
                            }
                        }
                    }
                    if model.isLoading {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                        .listRowSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .refreshable { await model.refresh() }
            }
        }
        .navigationTitle(model.title ?? "Playlist")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if let first = model.rows.first {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.play(from: first.entry.id, in: app.player)
                    } label: {
                        Label("Play", systemImage: "play.fill")
                    }
                }
            }
        }
    }
}

import MatineeKit
import SwiftUI

struct PlaylistRouteView: View {
    @Environment(AppState.self) private var app
    let id: String
    let title: String?

    @State private var model: PlaylistLoader?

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
                model = PlaylistLoader(store: app.store, worker: app.worker, dearrow: app.dearrow, id: id, title: title)
            }
            model?.load()
        }
        .onDisappear { model?.cancel() }
    }
}

struct PlaylistView: View {
    @Environment(AppState.self) private var app
    @Bindable var model: PlaylistLoader

    var body: some View {
        Group {
            if model.isLoading && model.rows.isEmpty {
                ProgressView("Loading playlist…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.error, model.rows.isEmpty {
                RetryPage(title: "Couldn't load playlist", message: error) { await model.refresh() }
            } else if model.rows.isEmpty {
                ContentUnavailableView("Empty playlist", systemImage: "list.bullet.rectangle")
            } else {
                List {
                    ForEach(model.rows) { row in
                        VideoButton(item: row.item, play: { model.play(from: row.id, in: app.player) }) {
                            VideoRowView(item: row.item, progress: row.progress)
                        }
                        .contextMenu { VideoMenu(app: app, item: row.item) }
                    }
                    if model.isLoading { LoadingRow() }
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

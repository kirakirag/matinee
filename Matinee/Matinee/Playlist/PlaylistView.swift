import MatineeKit
import SwiftUI

struct PlaylistView: View {
    let section: AppSection
    let id: String
    let title: String?
    @State private var model: PlaylistLoader
    private var actions = VideoActions()
    private var nav: Navigator { actions.nav }
    private var player: PlaybackController? { actions.player }

    @State private var selection: String?
    @State private var listFocus = 0

    init(section: AppSection, store: Store, worker: WorkerClient, dearrow: DeArrowService, id: String, title: String?) {
        self.section = section
        self.id = id
        self.title = title
        _model = State(initialValue: PlaylistLoader(store: store, worker: worker, dearrow: dearrow, id: id, title: title))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.title ?? title ?? "Playlist").font(.title2.weight(.semibold)).lineLimit(1)
                if let channel = model.channel { Text(channel).foregroundStyle(.secondary).lineLimit(1) }
                Spacer()
                if !model.rows.isEmpty {
                    Text("\(model.rows.count)\(model.finished ? "" : "+") videos").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(8)
            TableList(items: model.rows, selection: $selection, rowHeight: 78, focusRequest: listFocus,
                      onActivate: { row in if let player { model.play(from: row.id, in: player) } }, onDwell: { player?.prefetch($0.id) },
                      onKey: { actions.key($0.item, $1) }, onReachEnd: { model.load() },
                      thumbnailAhead: { $0.thumbnail },
                      contextMenu: [("Copy Link", { actions.copyLink($0.id) }),
                                    ("Save for Offline", { actions.save($0.item) }),
                                    ("Save Sound Only", { actions.save($0.item, soundOnly: true) })]) { row in
                VideoRow(item: row.item, showsChannel: row.entry.channel != nil, progress: row.progress) {
                    if let duration = row.entry.duration { RowNote(RowNote.duration(duration)) }
                }
            }
            .overlay {
                if model.rows.isEmpty, model.isLoading {
                    ProgressView()
                } else if model.rows.isEmpty, model.finished {
                    ContentUnavailableView("No videos", systemImage: "list.bullet.rectangle")
                }
            }
            if model.isLoading, !model.rows.isEmpty {
                ProgressView().controlSize(.small).padding(6)
            }
            if let error = model.error {
                Text(error).font(.caption).foregroundStyle(.secondary).padding(6)
            }
        }
        .onChange(of: nav.copyRequest) {
            guard nav.section == section, nav.paths[section]?.last == .playlist(id: id, title: title),
                  let row = model.rows.first(where: { $0.id == selection }) else { return }
            actions.copyLink(row.id)
        }
        .onDeArrowChange { model.rebuild() }
        .onChange(of: model.rows.first?.id) { if selection == nil { selection = model.rows.first?.id } }
        .onAppear { listFocus += 1; model.load() }
        .onDisappear { model.cancel() }
    }
}

import MatineeKit
import SwiftUI

/// For You: Return plays, c opens the channel, d subscribes, s saves for offline, x is "Not interested", ⇧X hides the
/// channel, ⌘Z undoes that, ⌘R ranks again.
struct ForYouView: View {
    let model: ForYouModel
    private var actions = VideoActions()
    private var nav: Navigator { actions.nav }
    private var player: PlaybackController? { actions.player }
    @State private var selection: String?
    @State private var listFocus = 0
    @Environment(\.titleBarLeading) private var titleBarLeading

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("For You").font(.title2.weight(.semibold))
                    .padding(.leading, titleBarLeading)
                Spacer()
                if model.isLoading {
                    ProgressView().controlSize(.small)
                    Text("\(model.loaded) of \(model.seedTotal)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                } else if model.isRefining {
                    ProgressView().controlSize(.small)
                    Text("Refining…").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(8)
            TableList(items: model.rows, selection: $selection, rowHeight: 78, focusRequest: listFocus,
                      onActivate: { player?.open($0.item) }, onDwell: { player?.prefetch($0.id) }, onKey: { key($0, $1) },
                      thumbnailAhead: { $0.thumbnail ?? Thumbnail.frameURL($0.id) },
                      contextMenu: [("Copy Link", { actions.copyLink($0.id) }),
                                    ("Save for Offline", { actions.save($0.item) }),
                                    ("Save Sound Only", { actions.save($0.item, soundOnly: true) }),
                                    ("Not Interested", { dismiss($0, channel: false) }),
                                    ("Hide Channel", { dismiss($0, channel: true) })]) { row in
                SearchRowView(row: row)
            }
        }
        .overlay {
            if !model.hasHistory {
                ContentUnavailableView("Nothing to go on yet", systemImage: "sparkles",
                                       description: Text("Watch a few videos first."))
            } else if let error = model.error {
                ContentUnavailableView("No recommendations", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if model.rows.isEmpty, model.isLoading {
                ProgressView()
            }
        }
        .onChange(of: model.rows) {
            if selection == nil || !model.rows.contains(where: { $0.id == selection }) { selection = model.rows.first?.id }
        }
        .onChange(of: nav.refreshRequest) {
            guard nav.section == .forYou else { return }
            model.load(force: true)
        }
        .onChange(of: nav.copyRequest) {
            guard isFront, let selection else { return }
            actions.copyLink(selection)
        }
        // ⇧X and ⌘Z; a hidden or covered For You doesn't take them.
        .shortcut("x", .shift) { if let row = selectedRow { dismiss(row, channel: true) } }
        .shortcut("z", .command) { if model.session.undo() { nav.show(notice: "Brought back") } }
        .onDeArrowChange { model.rebuild() }
        .onAppear {
            listFocus += 1
            model.load()
        }
    }

    private var isFront: Bool { nav.section == .forYou && (nav.paths[.forYou]?.isEmpty ?? true) }

    private var selectedRow: EntryRow? { model.rows.first { $0.id == selection } }

    /// The selection moves to the next row first, so the list doesn't jump to the top.
    private func dismiss(_ row: EntryRow, channel: Bool) {
        if let i = model.rows.firstIndex(where: { $0.id == row.id }) {
            let rest = model.rows[(i + 1)...].first { !channel || $0.entry.channelId != row.entry.channelId }
            selection = rest?.id ?? (i > 0 ? model.rows[i - 1].id : nil)
        }
        model.session.dismiss(row.entry, hideChannel: channel)
        let name = row.entry.channel ?? "this channel"
        nav.show(notice: channel ? "Hiding \(name) · ⌘Z to undo" : "Not interested · ⌘Z to undo")
    }

    private func key(_ row: EntryRow, _ key: Character) -> Bool {
        guard key == "x" else { return actions.key(row.item, key) }
        dismiss(row, channel: false)
        return true
    }
}

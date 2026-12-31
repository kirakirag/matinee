import MatineeKit
import SwiftUI

struct HistoryView: View {
    @State private var model: HistoryModel
    private var actions = VideoActions()
    private var nav: Navigator { actions.nav }
    private var player: PlaybackController? { actions.player }
    @Environment(SyncController.self) private var sync: SyncController?

    @State private var showFilter = false
    @State private var selection: String?
    @State private var listFocus = 0
    @FocusState private var filterFocused: Bool

    init(store: Store, dearrow: DeArrowService) {
        _model = State(initialValue: HistoryModel(store: store, dearrow: dearrow, keepUndoStack: true))
    }

    var body: some View {
        VStack(spacing: 0) {
            if showFilter {
                TextField("Filter history", text: $model.query)
                    .textFieldStyle(.roundedBorder)
                    .focused($filterFocused)
                    .onKeyPress(.downArrow) {
                        if selection == nil { selection = model.shown.first?.id }
                        listFocus += 1
                        return .handled
                    }
                    .onKeyPress(.escape) { closeFilter(); return .handled }
                    .padding(8)
            }
            TableList(items: model.shown, selection: $selection, rowHeight: 78, focusRequest: listFocus,
                      onActivate: { player?.open($0.item) }, onDwell: { player?.prefetch($0.id) }, onKey: { actions.key($0.item, $1) },
                      thumbnailAhead: { $0.thumbnail },
                      contextMenu: [("Copy Link", { actions.copyLink($0.id) }),
                                    ("Save for Offline", { actions.save($0.item) }),
                                    ("Save Sound Only", { actions.save($0.item, soundOnly: true) }),
                                    ("Remove from History", { remove($0) })]) { item in
                VideoRow(item: item.item, progress: item.progress) { RowNote(item.entry.watchedAt) }
            }
        }
        .overlay {
            if !model.items.isEmpty, model.shown.isEmpty {
                ContentUnavailableView.search(text: model.query)
            }
        }
        .onDeArrowChange { model.rebuild() }
        .onChange(of: nav.filterRequest) {
            guard nav.section == .history, nav.paths[.history]?.isEmpty ?? true else { return }
            showFilter = true
            filterFocused = true
        }
        .onChange(of: nav.copyRequest) {
            guard nav.section == .history, nav.paths[.history]?.isEmpty ?? true,
                  let item = model.shown.first(where: { $0.id == selection }) else { return }
            actions.copyLink(item.id)
        }
        .onChange(of: nav.deleteRequest) {
            guard isFront, let item = model.shown.first(where: { $0.id == selection }) else { return }
            remove(item)
        }
        // ⌘Z puts back the last one removed (a covered or hidden History doesn't take it).
        .shortcut("z", .command, disabled: !isFront || model.recentlyRemoved == nil) {
            if let entry = model.undoRemove() { selection = entry.id }
        }
        .onAppear { listFocus += 1 }
        // The stack root reappears on every pop, so loading is tied to entering the section, not to appearing:
        // a pop keeps the list as it was, while coming back to History shows what was watched meanwhile.
        .onChange(of: nav.section) { _, s in if s == .history { Task { await model.reload() } } }
        .onChange(of: sync?.historyRevision) { if nav.section == .history { Task { await model.reload() } } }
        .onChange(of: player?.isPresented) { _, shown in if shown == false, nav.section == .history { Task { await model.reload() } } }
        .task {
            guard !model.isLoaded else { return }
            model.onError = { [nav] in nav.show(notice: $0) }
            await model.reload()
        }
    }

    private var isFront: Bool { nav.section == .history && (nav.paths[.history]?.isEmpty ?? true) }

    /// Removes it at once, the selection moving to the next row; ⌘Z undoes it.
    private func remove(_ item: HistoryItem) {
        if let i = model.shown.firstIndex(where: { $0.id == item.id }) {
            selection = model.shown.indices.contains(i + 1) ? model.shown[i + 1].id : (i > 0 ? model.shown[i - 1].id : nil)
        }
        model.remove(item)
        nav.show(notice: "Removed from History · ⌘Z to undo")
    }

    private func closeFilter() {
        model.query = ""
        showFilter = false
        listFocus += 1
    }
}

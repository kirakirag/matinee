import MatineeKit
import SwiftUI

struct HistoryView: View {
    @State private var model: HistoryModel
    @Environment(Navigator.self) private var nav
    @Environment(PlaybackController.self) private var player: PlaybackController?
    @Environment(DownloadManager.self) private var downloads: DownloadManager?
    @Environment(Subscriptions.self) private var subscriptions: Subscriptions?
    @Environment(SyncController.self) private var sync: SyncController?

    @AppStorage("dearrowTitles") private var dearrowTitles = true
    @AppStorage("dearrowThumbnails") private var dearrowThumbnails = true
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
                      onActivate: { open($0) }, onDwell: { player?.prefetch($0.id) }, onKey: { $1 == "s" ? save($0) : channelKey($0.entry.channelId, $0.entry.channelName, $1) },
                      thumbnailAhead: { $0.thumbnail },
                      contextMenu: [("Copy Link", { nav.copy(YouTubeURL.watchURL(videoId: $0.entry.videoId)) }),
                                    ("Save for Offline", { _ = save($0) }),
                                    ("Remove from History", { remove($0) })]) { item in
                HistoryRow(item: item)
            }
        }
        .overlay {
            if !model.items.isEmpty, model.shown.isEmpty {
                ContentUnavailableView.search(text: model.query)
            }
        }
        .onChange(of: dearrowTitles) { model.rebuild() }
        .onChange(of: dearrowThumbnails) { model.rebuild() }
        .onChange(of: nav.filterRequest) {
            guard nav.section == .history, nav.paths[.history]?.isEmpty ?? true else { return }
            showFilter = true
            filterFocused = true
        }
        .onChange(of: nav.copyRequest) {
            guard nav.section == .history, nav.paths[.history]?.isEmpty ?? true,
                  let item = model.shown.first(where: { $0.id == selection }) else { return }
            nav.copy(YouTubeURL.watchURL(videoId: item.entry.videoId))
        }
        .onChange(of: nav.deleteRequest) {
            guard isFront, let item = model.shown.first(where: { $0.id == selection }) else { return }
            remove(item)
        }
        // ⌘Z puts back the last one removed (a covered or hidden History doesn't take it).
        .background {
            Button("") { if let entry = model.undoRemove() { selection = entry.id } }.keyboardShortcut("z", modifiers: .command).opacity(0).allowsHitTesting(false)
                .disabled(!isFront || model.recentlyRemoved == nil)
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

    private func open(_ item: HistoryItem) {
        let e = item.entry
        player?.open(.init(videoId: e.videoId, title: e.title, channelName: e.channelName, channelId: e.channelId,
                           lengthSeconds: e.lengthSeconds, publishedAt: e.publishedAt,
                           displayTitle: item.title, thumbnailURL: item.thumbnail))
    }

    private func save(_ item: HistoryItem) -> Bool {
        let e = item.entry
        downloads?.save(videoId: e.videoId, title: e.title, channelName: e.channelName, channelId: e.channelId,
                        lengthSeconds: e.lengthSeconds)
        return downloads != nil
    }

    /// `c` opens the video's channel, `d` subscribes to it or unsubscribes.
    private func channelKey(_ id: String?, _ name: String, _ key: Character) -> Bool {
        if key == "d", let subscriptions { subscriptions.toggle(id, name: name); return true }
        guard key == "c", let id, ChannelID.isValid(id) else { return false }
        nav.push(.channel(.id(id), name: name))
        return true
    }

    private func closeFilter() {
        model.query = ""
        showFilter = false
        listFocus += 1
    }
}

private struct HistoryRow: View {
    let item: HistoryItem
    private var entry: HistoryEntry { item.entry }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Thumbnail(videoId: entry.videoId, url: item.thumbnail, channelId: entry.channelId).frame(width: 120)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.body.weight(.medium)).lineLimit(2)
                Text(entry.channelName).foregroundStyle(.secondary).lineLimit(1)
                Text(entry.watchedAt, format: .relative(presentation: .named))
                    .font(.caption).foregroundStyle(.tertiary)
                if let progress = item.progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear).controlSize(.small).frame(maxWidth: 160)
                }
            }
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

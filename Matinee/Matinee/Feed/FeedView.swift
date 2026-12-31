import MatineeKit
import SwiftUI

struct FeedView: View {
    let model: FeedModel
    private var actions = VideoActions()
    private var nav: Navigator { actions.nav }
    private var player: PlaybackController? { actions.player }
    private var subscriptions: Subscriptions? { actions.subscriptions }

    @State private var query = ""
    @State private var showFilter = false
    @State private var selection: String?
    @State private var listFocus = 0
    @FocusState private var filterFocused: Bool

    @State private var shown: [FeedRow] = []
    /// Channels instead of their videos; kept across launches.
    @AppStorage("subscriptionsShowChannels") private var showChannels = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Picker("Show", selection: $showChannels) {
                    Text("Videos").tag(false)
                    Text("Channels").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Text("tab").font(.caption.monospaced()).foregroundStyle(.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
            }
            .padding(.top, 8)
            if showFilter {
                TextField(showChannels ? "Filter channels" : "Filter subscriptions", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($filterFocused)
                    .onKeyPress(.downArrow) {
                        if selection == nil { selection = shown.first?.id }
                        listFocus += 1
                        return .handled
                    }
                    .onKeyPress(.escape) { closeFilter(); return .handled }
                    .padding(8)
            }
            if showChannels, let subscriptions {
                ChannelsList(subscriptions: subscriptions, query: query, focusRequest: listFocus)
            } else {
                TableList(items: shown, selection: $selection, rowHeight: 78, focusRequest: listFocus,
                          onActivate: { player?.open($0.item) }, onDwell: { player?.prefetch($0.id) }, onKey: { actions.key($0.item, $1) },
                          thumbnailAhead: { $0.thumbnail ?? Thumbnail.frameURL($0.id) },
                          contextMenu: [("Copy Link", { actions.copyLink($0.id) }),
                                        ("Save for Offline", { actions.save($0.item) }),
                                        ("Save Sound Only", { actions.save($0.item, soundOnly: true) })]) { row in
                    VideoRow(item: row.item, progress: row.progress) { RowNote(row.video.publishedAt) }
                }
                if let failed = model.lastResult?.failed, !failed.isEmpty {
                    Text("\(failed.count) channels didn't refresh")
                        .font(.caption).foregroundStyle(.secondary).padding(6)
                }
            }
        }
        .overlay {
            if !showChannels, !model.rows.isEmpty, shown.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .onChange(of: query) { filter() }
        .onChange(of: model.rows) { filter() }
        .onChange(of: nav.filterRequest) {
            guard nav.section == .subscriptions, nav.paths[.subscriptions]?.isEmpty ?? true else { return }
            showFilter = true
            filterFocused = true
        }
        .onChange(of: showChannels) { listFocus += 1 }
        // Tab switches Videos and Channels, from the list or the filter field.
        .shortcut(.tab) { showChannels.toggle() }
        .onChange(of: nav.copyRequest) {
            guard !showChannels, nav.section == .subscriptions, nav.paths[.subscriptions]?.isEmpty ?? true,
                  let row = shown.first(where: { $0.id == selection }) else { return }
            actions.copyLink(row.id)
        }
        .onChange(of: nav.refreshRequest) {
            guard nav.section == .subscriptions else { return }
            Task { await model.refresh() }
        }
        .onDeArrowChange { model.rebuild() }
        .onAppear { listFocus += 1; filter() }
        .task { await model.load() }
    }

    private func filter() {
        let q = HistoryFilter.Query(query)
        shown = q.isEmpty ? model.rows : model.rows.filter { q.matches($0.title, $0.video.channelName) }
    }

    private func closeFilter() {
        query = ""
        showFilter = false
        listFocus += 1
    }
}

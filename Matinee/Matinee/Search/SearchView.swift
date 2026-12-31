import AppKit
import MatineeKit
import SwiftUI

struct SearchView: View {
    @Bindable var model: SearchModel
    private var actions = VideoActions()
    private var nav: Navigator { actions.nav }
    private var player: PlaybackController? { actions.player }
    private var subscriptions: Subscriptions? { actions.subscriptions }

    @State private var listFocus = 0
    @State private var suggestionFocus = 0
    @State private var suggestionSelection: String?
    /// True from the field taking focus until a search runs or focus moves to the results.
    @State private var suggesting = false
    @State private var visible = false
    @Environment(\.titleBarLeading) private var titleBarLeading
    /// The last `searchFocusRequest` acted on; a newer one is handled on appearing if it came while hidden.
    @State private var seenFocusRequest = 0
    @FocusState private var fieldFocused: Bool

    private var showSuggestions: Bool {
        suggesting && model.query != model.searched && !model.suggestions.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Search YouTube", text: $model.query)
                    .padding(.leading, titleBarLeading)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit { submit() }
                    .onKeyPress(.downArrow) { down() }
                    .onKeyPress(.escape) {
                        guard !model.rows.isEmpty || model.isSearching else { return .ignored }
                        focusResults()
                        return .handled
                    }
                HStack {
                    Picker("Sort", selection: $model.filter.sort) {
                        ForEach(SearchFilter.Sort.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker("Date", selection: $model.filter.date) {
                        ForEach(SearchFilter.UploadDate.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker("Type", selection: $model.filter.type) {
                        ForEach(SearchFilter.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker("Duration", selection: $model.filter.duration) {
                        ForEach(SearchFilter.Length.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Text("⌥1–⌥4").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            .padding(8)
            // ⌥1–⌥4 step through Sort, Date, Type and Duration (⇧ goes back), even while typing in the field.
            .background {
                ForEach(0..<8, id: \.self) { i in
                    let back = i >= 4, n = i % 4
                    Color.clear.shortcut(KeyEquivalent(Character("\(n + 1)")), back ? [.option, .shift] : .option) { cycleFilter(n, by: back ? -1 : 1) }
                }
            }
            TableList(items: model.rows, selection: $model.selection, rowHeight: 78, focusRequest: listFocus,
                      onActivate: { endSuggesting(); activate($0) },
                      onDwell: { endSuggesting(); if $0.entry.kind == .video { player?.prefetch($0.id) } },
                      onKey: { key($0, $1) }, onReachEnd: { model.loadMore() }, onRowShown: { model.rowShown($0) },
                      thumbnailAhead: { $0.entry.kind == .video ? $0.thumbnail ?? Thumbnail.frameURL($0.id) : nil },
                      contextMenu: [("Copy Link", { nav.copy(link($0)) }), ("Save for Offline", { if $0.entry.kind == .video { actions.save($0.item) } }),
                                    ("Save Sound Only", { if $0.entry.kind == .video { actions.save($0.item, soundOnly: true) } })]) { row in
                SearchRowView(row: row)
            }
            .overlay { status }
            // Over the results rather than above them, so the field and filters never move.
            .overlay(alignment: .top) {
                if showSuggestions {
                    TableList(items: model.suggestions, selection: $suggestionSelection, rowHeight: 24, focusRequest: suggestionFocus,
                              onActivate: { model.query = $0.text; submit(); focusResults() }) { s in
                        Text(s.text).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: CGFloat(model.suggestions.count) * 24 + 12)
                    .background(.background)
                    .overlay(alignment: .bottom) { Divider() }
                    .shadow(radius: 4, y: 2)
                }
            }
            if model.waitingForMore {
                ProgressView().controlSize(.small).padding(6)
            }
            if let notice = model.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary).padding(6)
            }
        }
        .onChange(of: model.query) {
            if fieldFocused { suggesting = true }   // typing after a search brings suggestions back
            model.queryChanged()
        }
        .onChange(of: model.filter) { model.filterChanged() }
        .onChange(of: fieldFocused) { _, focused in if focused { suggesting = true } }
        // A hidden tab can't take focus, so a request that comes with the switch here is handled in onAppear.
        .onChange(of: nav.searchFocusRequest) { _, request in
            guard visible else { return }
            seenFocusRequest = request
            fieldFocused = true
        }
        .onChange(of: nav.copyRequest) {
            guard nav.section == .search, nav.paths[.search]?.isEmpty ?? true,
                  let row = model.rows.first(where: { $0.id == model.selection }) else { return }
            nav.copy(link(row))
        }
        .onDeArrowChange { model.rebuild() }
        .onChange(of: subscriptions?.ids) { model.rebuild() }
        .onAppear {
            visible = true
            if nav.searchFocusRequest != seenFocusRequest || model.rows.isEmpty {
                seenFocusRequest = nav.searchFocusRequest
                fieldFocused = true
            } else {
                listFocus += 1
            }
        }
        .onDisappear { visible = false }
    }

    @ViewBuilder private var status: some View {
        if let error = model.failure.map(SearchModel.message) {
            ContentUnavailableView("Search failed", systemImage: "exclamationmark.triangle", description: Text(error))
        } else if model.isSearching, model.rows.isEmpty {
            ProgressView()
        } else if let searched = model.searched, !model.isSearching, model.rows.isEmpty {
            ContentUnavailableView.search(text: searched)
        }
    }

    private func cycleFilter(_ n: Int, by step: Int) {
        switch n {
        case 0: model.filter.sort = model.filter.sort.cycled(by: step)
        case 1: model.filter.date = model.filter.date.cycled(by: step)
        case 2: model.filter.type = model.filter.type.cycled(by: step)
        default: model.filter.duration = model.filter.duration.cycled(by: step)
        }
    }

    private func endSuggesting() {
        if suggesting { suggesting = false }
    }

    private func submit() {
        suggesting = false
        if let link = PastedLink.parse(model.query) { nav.open(link); return }
        model.search()
    }

    private func focusResults() {
        endSuggesting()
        if model.rows.isEmpty {
            model.selectFirstOnArrival = true   // the first page is still loading
        } else if model.selection == nil {
            model.selection = model.rows.first?.id
        }
        listFocus += 1
    }

    private func down() -> KeyPress.Result {
        if showSuggestions {
            suggestionSelection = model.suggestions.first?.id
            suggestionFocus += 1
            return .handled
        }
        guard !model.rows.isEmpty || model.isSearching else { return .ignored }
        focusResults()
        return .handled
    }

    private func activate(_ row: EntryRow) {
        let e = row.entry
        switch e.kind {
        case .video:
            player?.open(row.item)
        case .channel:
            nav.push(.channel(.id(e.id), name: e.title))
        case .playlist:
            nav.push(.playlist(id: e.id, title: e.title))
        }
    }

    private func link(_ row: EntryRow) -> URL? {
        switch row.entry.kind {
        case .video: YouTubeURL.watchURL(videoId: row.entry.id)
        case .channel: YouTubeURL.channel(.id(row.entry.id)).url
        case .playlist: YouTubeURL.playlist(row.entry.id).url
        }
    }

    private func key(_ row: EntryRow, _ key: Character) -> Bool {
        switch row.entry.kind {
        case .video: return actions.key(row.item, key)
        case .channel where key == "d":
            subscriptions?.toggle(row.id, name: row.entry.title, thumbnail: row.entry.thumbnail)
            return subscriptions != nil
        default: return false
        }
    }
}

/// A search result row; For You uses it too.
struct SearchRowView: View {
    let row: EntryRow

    var body: some View {
        switch row.entry.kind {
        case .video:
            VideoRow(item: row.item, showsChannel: row.entry.channel != nil, progress: row.progress) { RowNote(details) }
        case .playlist:
            VideoRow(item: row.item, showsChannel: row.entry.channel != nil) {
                if let count = row.entry.count { RowNote("\(count) videos") }
            }
        case .channel:
            HStack(alignment: .top, spacing: 10) {
                Avatar(url: row.thumbnail, size: 60).frame(width: 120)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.title).font(.body.weight(.medium)).lineLimit(2)
                    if row.subscribed {
                        Text("Subscribed").font(.caption.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: .capsule)
                    }
                }
            }
            .listRow()
        }
    }

    private var details: String {
        [row.entry.duration.map(RowNote.duration), row.entry.views.map { "\($0.formatted(.number.notation(.compactName))) views" }]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

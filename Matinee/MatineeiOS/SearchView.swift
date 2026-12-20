import MatineeKit
import Observation
import SwiftUI

struct SearchRowItem: Identifiable, Equatable {
    let entry: ListedEntry
    let title: String
    let thumbnail: URL?
    let progress: Double?
    var id: String { entry.id }
}

@MainActor @Observable
final class SearchModel {
    private static let firstPageSize = 15
    private static let pageSize = 20

    var query = ""
    var filter = SearchFilter()
    private(set) var searched: String?
    private(set) var rows: [SearchRowItem] = []
    private(set) var suggestions: [String] = []
    private(set) var isSearching = false
    private(set) var isLoadingMore = false
    private(set) var error: String?

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let worker: WorkerClient
    @ObservationIgnored private let dearrow: DeArrowService
    @ObservationIgnored private let suggestionService: SuggestionService
    @ObservationIgnored private var pager = SearchPager()
    @ObservationIgnored private var gate = SuggestionGate()
    @ObservationIgnored private var entries: [ListedEntry] = []
    @ObservationIgnored private var progress: [String: Double] = [:]
    @ObservationIgnored private var branding: [String: Branding] = [:]
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var suggestionTask: Task<Void, Never>?

    var hasActiveFilter: Bool { filter != SearchFilter() }

    init(store: Store, worker: WorkerClient, dearrow: DeArrowService, suggestions: SuggestionService = SuggestionService()) {
        self.store = store
        self.worker = worker
        self.dearrow = dearrow
        self.suggestionService = suggestions
    }

    func queryChanged() {
        suggestionTask?.cancel()
        let token = gate.begin()
        let q = query
        guard !q.trimmingCharacters(in: .whitespaces).isEmpty,
              q != searched,
              PastedLink.parse(q) == nil else {
            suggestions = []
            return
        }
        let service = suggestionService
        suggestionTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let list = (try? await service.suggestions(for: q)) ?? []
            guard gate.accepts(token) else { return }
            suggestions = list
        }
    }

    func search(onLink: ((PastedLink) -> Void)? = nil) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if let link = PastedLink.parse(q), let onLink {
            gate.submit()
            suggestionTask?.cancel()
            suggestions = []
            onLink(link)
            return
        }
        searched = q
        gate.submit()
        suggestionTask?.cancel()
        suggestions = []
        searchTask?.cancel()
        error = nil
        isSearching = true
        isLoadingMore = false
        entries = []
        rebuild()
        let token = pager.start()
        let url = YouTubeURL.search(q, filter)

        searchTask = Task {
            do {
                let page = try await worker.list(url, first: Self.firstPageSize)
                guard !Task.isCancelled, let new = pager.received(page, token: token) else { return }
                isSearching = false
                entries = new
                rebuild()
                decorate(new)
            } catch is CancellationError {
                return
            } catch {
                guard pager.failed(token: token) else { return }
                isSearching = false
                entries = []
                rebuild()
                self.error = PlaybackFailure.classify(error).message
            }
        }
    }

    func filterChanged() {
        guard let searched else { return }
        query = searched
        search()
    }

    func loadMoreIfNeeded(current row: SearchRowItem) {
        guard let index = entries.firstIndex(where: { $0.id == row.id }),
              pager.wantsMore(rows: entries.count, lastShown: index),
              let cursor = pager.cursor,
              let token = pager.loadMore() else { return }
        isLoadingMore = true
        Task {
            do {
                let page = try await worker.more(cursor: cursor, n: Self.pageSize)
                guard let new = pager.received(page, token: token) else { return }
                isLoadingMore = false
                entries += new
                rebuild()
                decorate(new)
            } catch {
                guard pager.failed(token: token) else { return }
                isLoadingMore = false
            }
        }
    }

    func rebuild() {
        let defaults = UserDefaults.standard
        let useTitles = defaults.object(forKey: "dearrowTitles") as? Bool ?? true
        let useThumbnails = defaults.object(forKey: "dearrowThumbnails") as? Bool ?? true
        rows = entries.map { e in
            let b = e.kind == .video ? branding[e.id] : nil
            let dearrowThumb = useThumbnails ? b?.thumbnailTime.flatMap { DeArrow.thumbnailURL(videoId: e.id, time: $0) } : nil
            return SearchRowItem(
                entry: e,
                title: (useTitles ? b?.title : nil) ?? e.title,
                thumbnail: e.kind == .channel ? e.thumbnail : dearrowThumb,
                progress: e.kind == .video ? progress[e.id] : nil
            )
        }
    }

    private func decorate(_ new: [ListedEntry]) {
        let store = self.store, dearrow = self.dearrow
        let videoIds = new.filter { $0.kind == .video }.map(\.id)
        Task {
            progress = await Task.detached { (try? store.progress()) ?? [:] }.value
            rebuild()
            guard !videoIds.isEmpty else { return }
            branding.merge(await dearrow.branding(for: videoIds)) { $1 }
            rebuild()
        }
    }
}

struct SearchView: View {
    @Environment(AppState.self) private var app
    @Bindable var model: SearchModel
    @Binding var path: [SubscriptionDestination]
    let onOpenSettings: () -> Void

    @State private var showFilters = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if !model.suggestions.isEmpty {
                    List(model.suggestions, id: \.self) { text in
                        Button {
                            model.query = text
                            model.search(onLink: handleLink)
                        } label: {
                            Label(text, systemImage: "magnifyingglass")
                                .foregroundStyle(.primary)
                        }
                    }
                    .listStyle(.plain)
                } else if model.isSearching {
                    ProgressView("Searching…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error = model.error {
                    ContentUnavailableView {
                        Label("Search failed", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { model.search(onLink: handleLink) }
                    }
                } else if model.rows.isEmpty {
                    if let searched = model.searched {
                        ContentUnavailableView.search(text: searched)
                    } else {
                        ContentUnavailableView(
                            "Search YouTube",
                            systemImage: "magnifyingglass",
                            description: Text("Find videos, channels, and playlists, or paste a link.")
                        )
                    }
                } else {
                    List {
                        ForEach(model.rows) { row in
                            Button { open(row) } label: {
                                entryView(row)
                            }
                            .buttonStyle(PrefetchButtonStyle {
                                if row.entry.kind == .video { app.prefetch(row.entry.id) }
                            })
                            .contextMenu { contextMenu(row) }
                            .onAppear { model.loadMoreIfNeeded(current: row) }
                        }
                        if model.isLoadingMore {
                            HStack {
                                Spacer()
                                ProgressView()
                                Spacer()
                            }
                            .listRowSeparator(.hidden)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            // The empty and loading states have blank space; this makes a tap anywhere in it count.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .navigationTitle("Search")
            // Tapping or scrolling the results puts the keyboard away.
            .scrollDismissesKeyboard(.immediately)
            .simultaneousGesture(TapGesture().onEnded { fieldFocused = false }, including: fieldFocused ? .gesture : .subviews)
            .safeAreaInset(edge: .bottom) {
                BottomField(text: $model.query, prompt: "Search or paste a link", focus: $fieldFocused,
                            focusOnAppear: true, onSubmit: { model.search(onLink: handleLink) }) {
                    Button { showFilters = true } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(model.hasActiveFilter ? Color.accentColor : .primary)
                    .accessibilityLabel("Filters")
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
            .onChange(of: model.query) { model.queryChanged() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showFilters) {
                SearchFilterSheet(filter: $model.filter) {
                    model.filterChanged()
                }
                .modifier(SyncFileAlerts())
                .presentationDetents([.medium])
            }
            .navigationDestination(for: SubscriptionDestination.self) { dest in
                SubscriptionDestinationView(destination: dest, path: $path)
            }
        }
    }

    @ViewBuilder
    private func entryView(_ row: SearchRowItem) -> some View {
        let entry = row.entry
        switch entry.kind {
        case .video:
            let meta = entry.views.flatMap { $0 > 0 ? Formatters.views($0) : nil }
            VideoRowView(
                videoId: entry.id,
                title: row.title,
                channelName: entry.channel,
                channelId: entry.channelId,
                thumbnailURL: row.thumbnail,
                durationSeconds: entry.duration,
                metadata: meta,
                progress: row.progress
            )
        case .channel:
            HStack(spacing: 12) {
                ChannelAvatarView(url: entry.thumbnail, name: entry.title, size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(app.subscriptions.contains(entry.id) ? "Subscribed" : "Channel")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(app.subscriptions.contains(entry.id) ? "Subscribed" : "Subscribe") {
                    app.subscriptions.toggle(entry.id, name: entry.title, thumbnail: entry.thumbnail)
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        case .playlist:
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(.secondarySystemFill))
                    .frame(width: 132, height: 74)
                    .overlay {
                        VStack(spacing: 4) {
                            Image(systemName: "list.bullet.rectangle")
                                .font(.title3)
                            if let count = entry.count {
                                Text(Formatters.count(count, singular: "video", plural: "videos"))
                                    .font(.caption2.weight(.medium))
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if let channel = entry.channel, !channel.isEmpty {
                        Text(channel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text("Playlist")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
    }

    @ViewBuilder
    private func contextMenu(_ row: SearchRowItem) -> some View {
        let entry = row.entry
        if entry.kind == .video, let cid = entry.channelId, ChannelID.isValid(cid) {
            Button {
                path.append(.channel(.id(cid), name: entry.channel))
            } label: {
                Label("Open Channel", systemImage: "person.circle")
            }
        }
        if entry.kind == .video {
            Menu {
                Button("Best") {
                    app.downloads.save(videoId: entry.id, title: entry.title,
                                       channelName: entry.channel ?? "", channelId: entry.channelId,
                                       lengthSeconds: entry.duration)
                }
                ForEach([1080, 720, 480], id: \.self) { h in
                    Button("\(h)p") {
                        app.downloads.save(videoId: entry.id, title: entry.title,
                                           channelName: entry.channel ?? "", channelId: entry.channelId,
                                           lengthSeconds: entry.duration, maxHeight: h)
                    }
                }
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
        }
        if entry.kind == .video, let url = YouTubeURL.watchURL(videoId: entry.id) {
            ShareLink(item: url) {
                Label("Share Link", systemImage: "square.and.arrow.up")
            }
        }
        if entry.kind == .channel {
            Button {
                app.subscriptions.toggle(entry.id, name: entry.title, thumbnail: entry.thumbnail)
            } label: {
                Label(app.subscriptions.contains(entry.id) ? "Unsubscribe" : "Subscribe",
                      systemImage: app.subscriptions.contains(entry.id) ? "person.badge.minus" : "person.badge.plus")
            }
        }
    }

    private func open(_ row: SearchRowItem) {
        let entry = row.entry
        switch entry.kind {
        case .video:
            app.player.open(.init(
                videoId: entry.id,
                title: entry.title,
                channelName: entry.channel ?? "",
                channelId: entry.channelId,
                lengthSeconds: entry.duration,
                publishedAt: nil,
                displayTitle: row.title,
                thumbnailURL: row.thumbnail
            ))
        case .channel:
            path.append(.channel(.id(entry.id), name: entry.title))
        case .playlist:
            path.append(.playlist(entry.id, title: entry.title))
        }
    }

    private func handleLink(_ link: PastedLink) { app.openLink(link) }
}

private struct SearchFilterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var filter: SearchFilter
    let onApply: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Picker("Sort by", selection: $filter.sort) {
                    ForEach(SearchFilter.Sort.allCases, id: \.self) { s in
                        Text(s.title).tag(s)
                    }
                }
                Picker("Upload date", selection: $filter.date) {
                    ForEach(SearchFilter.UploadDate.allCases, id: \.self) { d in
                        Text(d.title).tag(d)
                    }
                }
                Picker("Type", selection: $filter.type) {
                    ForEach(SearchFilter.Kind.allCases, id: \.self) { t in
                        Text(t.title).tag(t)
                    }
                }
                Picker("Duration", selection: $filter.duration) {
                    ForEach(SearchFilter.Length.allCases, id: \.self) { l in
                        Text(l.title).tag(l)
                    }
                }
                if filter != SearchFilter() {
                    Button("Reset filters") {
                        filter = SearchFilter()
                    }
                }
            }
            .navigationTitle("Filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        onApply()
                        dismiss()
                    }
                }
            }
        }
    }
}

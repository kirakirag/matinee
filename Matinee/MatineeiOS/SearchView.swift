import MatineeKit
import Observation
import SwiftUI

extension SearchModel {
    var hasActiveFilter: Bool { filter != SearchFilter() }
    var error: String? { failure.map { PlaybackFailure.classify($0).message } }

    func search(onLink: (PastedLink) -> Void) {
        guard let link = PastedLink.parse(query.trimmingCharacters(in: .whitespacesAndNewlines)) else { return search() }
        endSuggestions()
        onLink(link)
    }
}

struct SearchView: View {
    @Environment(AppState.self) private var app
    @Bindable var model: SearchModel
    @Binding var path: [SubscriptionDestination]

    @State private var showFilters = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if !model.suggestions.isEmpty {
                    List(model.suggestions) { suggestion in
                        Button {
                            model.query = suggestion.text
                            model.search(onLink: handleLink)
                        } label: {
                            Label(suggestion.text, systemImage: "magnifyingglass")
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
                        ContentUnavailableView.search(text: searched.trimmingCharacters(in: .whitespacesAndNewlines))
                    } else {
                        ContentUnavailableView(
                            "Search YouTube",
                            systemImage: "magnifyingglass",
                            description: Text("Find videos, channels, and playlists, or paste a link.")
                        )
                    }
                } else {
                    List {
                        ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                            Button { open(row) } label: { entryView(row) }
                                .buttonStyle(PrefetchButtonStyle { if row.entry.kind == .video { app.prefetch(row.id) } })
                                .contextMenu { contextMenu(row) }
                                .onAppear { model.rowShown(index) }
                        }
                        if model.isLoadingMore {
                            LoadingRow()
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
            .toolbar { SettingsButton() }
            .sheet(isPresented: $showFilters) {
                SearchFilterSheet(filter: $model.filter) {
                    model.filterChanged()
                }
                .modifier(SyncFileAlerts())
                .presentationDetents([.medium])
            }
            .subscriptionDestinations(path: $path)
        }
    }

    @ViewBuilder
    private func entryView(_ row: EntryRow) -> some View {
        let entry = row.entry
        switch entry.kind {
        case .video:
            VideoRowView(item: row.item, metadata: entry.views.flatMap { $0 > 0 ? Formatters.views($0) : nil }, progress: row.progress)
        case .channel:
            let subscribed = app.subscriptions.contains(entry.id)
            HStack(spacing: 12) {
                Avatar(url: entry.thumbnail, name: entry.title, size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    Text(subscribed ? "Subscribed" : "Channel").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(subscribed ? "Subscribed" : "Subscribe") { toggleSubscription(entry) }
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
                            Image(systemName: "list.bullet.rectangle").font(.title3)
                            if let count = entry.count {
                                Text(Formatters.count(count, singular: "video", plural: "videos")).font(.caption2.weight(.medium))
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title).font(.subheadline.weight(.medium)).foregroundStyle(.primary).lineLimit(2)
                    if let channel = entry.channel, !channel.isEmpty {
                        Text(channel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text("Playlist").font(.caption).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
    }

    @ViewBuilder
    private func contextMenu(_ row: EntryRow) -> some View {
        switch row.entry.kind {
        case .video:
            VideoMenu(app: app, item: row.item, path: $path, qualities: true)
        case .channel:
            let subscribed = app.subscriptions.contains(row.id)
            Button(subscribed ? "Unsubscribe" : "Subscribe", systemImage: subscribed ? "person.badge.minus" : "person.badge.plus") {
                toggleSubscription(row.entry)
            }
        case .playlist: EmptyView()
        }
    }

    private func toggleSubscription(_ channel: ListedEntry) {
        app.subscriptions.toggle(channel.id, name: channel.title, thumbnail: channel.thumbnail)
    }

    private func open(_ row: EntryRow) {
        switch row.entry.kind {
        case .video: app.player.open(row.item)
        case .channel: path.append(.channel(.id(row.id), name: row.entry.title))
        case .playlist: path.append(.playlist(row.id, title: row.entry.title))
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
                Picker("Sort by", selection: $filter.sort) { ForEach(SearchFilter.Sort.allCases, id: \.self) { Text($0.title) } }
                Picker("Upload date", selection: $filter.date) { ForEach(SearchFilter.UploadDate.allCases, id: \.self) { Text($0.title) } }
                Picker("Type", selection: $filter.type) { ForEach(SearchFilter.Kind.allCases, id: \.self) { Text($0.title) } }
                Picker("Duration", selection: $filter.duration) { ForEach(SearchFilter.Length.allCases, id: \.self) { Text($0.title) } }
                if filter != SearchFilter() {
                    Button("Reset filters") { filter = SearchFilter() }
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

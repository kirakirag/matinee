import MatineeKit
import SwiftUI

struct HistoryView: View {
    @Environment(AppState.self) private var app
    @Bindable var model: HistoryModel
    @Binding var path: [SubscriptionDestination]
    @State private var filterOpen = false
    @FocusState private var filterFocused: Bool
    @Namespace private var glass

    /// Filtering at the bottom right, within thumb reach: a round glass button that morphs into a field above the tab
    /// bar, and back when the keyboard goes away with nothing typed.
    @ViewBuilder
    private var filterControl: some View {
        GlassEffectContainer {
            HStack {
                Spacer(minLength: 0)
                if filterOpen || !model.query.isEmpty {
                    BottomField(text: $model.query, prompt: "Filter history", focus: $filterFocused,
                                focusOnAppear: true, showsClear: false, glass: ("filter", glass), onSubmit: {}) {
                        Button {
                            model.query = ""
                            filterFocused = false
                            withAnimation(.smooth) { filterOpen = false }
                        } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                    }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close filter")
                    }
                } else {
                    Button {
                        withAnimation(.smooth) { filterOpen = true }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.title3)
                            .frame(width: 50, height: 50)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .glassEffectID("filter", in: glass)
                    .accessibilityLabel("Filter history")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .onChange(of: filterFocused) {
            if !filterFocused && model.query.isEmpty { withAnimation(.smooth) { filterOpen = false } }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if !model.isLoaded {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.items.isEmpty {
                    ContentUnavailableView(
                        "No watch history",
                        systemImage: "clock",
                        description: Text("Videos you play appear here.")
                    )
                } else if model.shown.isEmpty {
                    ContentUnavailableView.search(text: model.query)
                } else {
                    List {
                        ForEach(model.shown) { item in
                            VideoButton(item: item.item) {
                                VideoRowView(item: item.item, date: item.entry.watchedAt, progress: item.progress)
                            }
                            .swipeActions(edge: .trailing) {
                                Button("Remove", role: .destructive) { model.remove(item) }
                            }
                            .contextMenu {
                                VideoMenu(app: app, item: item.item, path: $path)
                                Button("Remove from History", role: .destructive) { model.remove(item) }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .refreshable { await model.reload() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())   // a tap in the blank space of the empty state counts too
            .navigationTitle("History")
            // Tapping or scrolling the list puts the keyboard away.
            .scrollDismissesKeyboard(.immediately)
            .simultaneousGesture(TapGesture().onEnded { filterFocused = false }, including: filterFocused ? .gesture : .subviews)
            .safeAreaInset(edge: .bottom) { filterControl }
            .toolbar { SettingsButton() }
            .subscriptionDestinations(path: $path)
            .banner(model.recentlyRemoved == nil ? nil : "Removed from History") { model.undoRemove() }
            .task { await model.reload() }
        }
    }
}

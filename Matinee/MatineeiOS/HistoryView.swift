import MatineeKit
import SwiftUI

struct HistoryView: View {
    @Environment(AppState.self) private var app
    @Bindable var model: HistoryModel
    @Binding var path: [SubscriptionDestination]
    let onOpenVideo: (HistoryItem) -> Void
    let onOpenSettings: () -> Void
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
                            Button { onOpenVideo(item) } label: {
                                VideoRowView(
                                    videoId: item.entry.videoId,
                                    title: item.title,
                                    channelName: item.entry.channelName,
                                    channelId: item.entry.channelId,
                                    thumbnailURL: item.thumbnail,
                                    durationSeconds: item.entry.lengthSeconds,
                                    publishedAt: item.entry.watchedAt,
                                    progress: item.progress
                                )
                            }
                            .buttonStyle(PrefetchButtonStyle { app.prefetch(item.entry.videoId) })
                            .swipeActions(edge: .trailing) {
                                Button("Remove", role: .destructive) {
                                    model.remove(item)
                                }
                            }
                            .contextMenu {
                                if let cid = item.entry.channelId, ChannelID.isValid(cid) {
                                    Button {
                                        path.append(.channel(.id(cid), name: item.entry.channelName))
                                    } label: {
                                        Label("Open Channel", systemImage: "person.circle")
                                    }
                                }
                                Button {
                                    app.downloads.save(videoId: item.entry.videoId, title: item.entry.title,
                                                       channelName: item.entry.channelName, channelId: item.entry.channelId,
                                                       lengthSeconds: item.entry.lengthSeconds)
                                } label: {
                                    Label("Download", systemImage: "arrow.down.circle")
                                }
                                if let url = YouTubeURL.watchURL(videoId: item.entry.videoId) {
                                    ShareLink(item: url) {
                                        Label("Share Link", systemImage: "square.and.arrow.up")
                                    }
                                }
                                Button("Remove from History", role: .destructive) {
                                    model.remove(item)
                                }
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
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .navigationDestination(for: SubscriptionDestination.self) { dest in
                SubscriptionDestinationView(destination: dest, path: $path)
            }
            .overlay(alignment: .bottom) {
                if model.recentlyRemoved != nil {
                    HStack(spacing: 12) {
                        Text("Removed from History")
                            .font(.subheadline)
                        Button("Undo") {
                            model.undoRemove()
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .task { await model.reload() }
        }
    }
}

import MatineeKit
import SwiftUI

struct ForYouView: View {
    @Environment(AppState.self) private var app
    @Bindable var model: ForYouModel
    @Binding var path: [SubscriptionDestination]

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if !model.hasHistory {
                    ContentUnavailableView(
                        "No recommendations yet",
                        systemImage: "sparkles",
                        description: Text("Watch a video to build your feed.")
                    )
                } else if model.rows.isEmpty {
                    if model.isLoading {
                        VStack(spacing: 10) {
                            ProgressView()
                            if model.seedTotal > 0 {
                                Text("Checking \(model.loaded) of \(model.seedTotal)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let error = model.error {
                        RetryPage(title: "Couldn't load For You", message: error) { await model.load(force: true)?.value }
                    } else {
                        ContentUnavailableView(
                            "Nothing new",
                            systemImage: "sparkles",
                            description: Text("Pull down to refresh.")
                        )
                    }
                } else {
                    VideoCollection(rows: model.rows, refresh: { await model.load(force: true)?.value }) { row, card in
                        VideoButton(item: row.item) {
                            if card {
                                VideoCardView(item: row.item, progress: row.progress)
                            } else {
                                VideoRowView(item: row.item, metadata: row.entry.views.flatMap { $0 > 0 ? Formatters.views($0) : nil },
                                             progress: row.progress)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button("Not interested") { model.session.dismiss(row.entry, hideChannel: false) }
                        }
                        .contextMenu {
                            VideoMenu(app: app, item: row.item, path: $path) {
                                Button("Not interested", systemImage: "hand.thumbsdown") {
                                    model.session.dismiss(row.entry, hideChannel: false)
                                }
                                if row.entry.channelId != nil {
                                    Button("Hide channel", systemImage: "nosign") {
                                        model.session.dismiss(row.entry, hideChannel: true)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("For You")
            .toolbar {
                if model.isRefining {
                    ToolbarItem(placement: .topBarLeading) {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Refining")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .fixedSize()
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Refining recommendations")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                SettingsButton()
            }
            .subscriptionDestinations(path: $path)
            .banner(model.session.canUndo ? "Hidden" : nil) { model.session.undo() }
            .task { await model.load()?.value }
            .onAppear { model.isVisible = true }
            .onDisappear { model.isVisible = false }
        }
    }
}

import MatineeKit
import SwiftUI

struct DownloadsView: View {
    @Environment(AppState.self) private var app
    @Bindable var manager: DownloadManager
    @Binding var path: [SubscriptionDestination]

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if manager.items.isEmpty {
                    ContentUnavailableView(
                        "No downloads",
                        systemImage: "arrow.down.circle",
                        description: Text("Save videos to watch offline.")
                    )
                } else {
                    List {
                        Section {
                            ForEach(manager.items) { item in
                                downloadRow(item)
                            }
                        } footer: {
                            if manager.totalBytes > 0 {
                                Text("\(DownloadFormat.bytes(manager.totalBytes)) used")
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Downloads")
            .toolbar { SettingsButton() }
            .subscriptionDestinations(path: $path)
            .banner(manager.notice)
        }
    }

    private func downloadRow(_ item: Download) -> some View {
        let isPaused = manager.isPaused(item.videoId)
        let prog = manager.progress[item.videoId]

        return HStack(alignment: .top, spacing: 12) {
            Button {
                if item.state == .done { app.player.open(item.item) }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Thumbnail(videoId: item.videoId, url: nil, channelId: item.channelId)
                        .frame(width: 112)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.shownTitle)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)

                        if !item.channelName.isEmpty {
                            Text(item.channelName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        statusLine(item, isPaused: isPaused, progress: prog)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .buttonStyle(.plain)

            if let action = action(for: item) {
                Button { action.run(item.videoId) } label: {
                    Image(systemName: action.icon)
                        .font(.title3)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(action.label)
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing) {
            Button("Delete", role: .destructive) {
                manager.delete(item.videoId)
            }
        }
        .contextMenu {
            if let cid = item.channelId, ChannelID.isValid(cid) {
                Button {
                    path.append(.channel(.id(cid), name: item.channelName))
                } label: {
                    Label("Open Channel", systemImage: "person.circle")
                }
            }
            if let action = action(for: item) {
                Button(action.title, systemImage: action.menuIcon) { action.run(item.videoId) }
            }
            Button("Delete", role: .destructive) {
                manager.delete(item.videoId)
            }
        }
    }

    @ViewBuilder
    private func statusLine(_ item: Download, isPaused: Bool, progress: DownloadItemProgress?) -> some View {
        switch item.state {
        case .done:
            if let bytes = item.bytes, bytes > 0 {
                Text(DownloadFormat.bytes(Int64(bytes)))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        case .queued:
            Text(isPaused ? "Paused" : "Waiting…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .downloading:
            VStack(alignment: .leading, spacing: 3) {
                ProgressView(value: progress?.fraction).controlSize(.small)
                if let p = progress, p.downloaded > 0 {
                    let total = p.total.flatMap { $0 > 0 ? " of \(DownloadFormat.bytes($0))" : nil } ?? ""
                    Text(DownloadFormat.bytes(p.downloaded) + total)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        case .failed(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }

    /// What can be done with a download that isn't finished, in its row and its long-press menu.
    private func action(for item: Download) -> (title: String, menuIcon: String, label: String, icon: String, run: (String) -> Void)? {
        switch item.state {
        case .downloading: ("Pause", "pause.circle", "Pause download", "pause.circle", { manager.pause($0) })
        case .queued where manager.isPaused(item.videoId): ("Resume", "play.circle", "Resume download", "play.circle", { manager.resume($0) })
        case .failed: ("Try Again", "arrow.clockwise", "Retry download", "arrow.clockwise.circle", { manager.retry($0) })
        default: nil
        }
    }
}

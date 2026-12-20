import MatineeKit
import SwiftUI

struct DownloadsView: View {
    @Environment(AppState.self) private var app
    @Bindable var manager: DownloadManager
    @Binding var path: [SubscriptionDestination]
    let onOpenSettings: () -> Void

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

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
                                Text("\(Self.byteFormatter.string(fromByteCount: manager.totalBytes)) used")
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Downloads")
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
                if let notice = manager.notice {
                    Text(notice)
                        .font(.subheadline)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
    }

    private func downloadRow(_ item: Download) -> some View {
        let isPaused = manager.isPaused(item.videoId)
        let prog = manager.progress[item.videoId]

        return HStack(alignment: .top, spacing: 12) {
            Button {
                if item.state == .done {
                    app.player.open(.init(
                        videoId: item.videoId,
                        title: item.title,
                        channelName: item.channelName,
                        channelId: item.channelId,
                        lengthSeconds: item.lengthSeconds,
                        publishedAt: nil
                    ))
                }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    ThumbnailView(videoId: item.videoId, url: nil, channelId: item.channelId)
                        .frame(width: 112)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title.isEmpty ? item.videoId : item.title)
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

            actionButton(item, isPaused: isPaused)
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
            if item.state == .downloading {
                Button { manager.pause(item.videoId) } label: {
                    Label("Pause", systemImage: "pause.circle")
                }
            } else if item.state == .queued && isPaused {
                Button { manager.resume(item.videoId) } label: {
                    Label("Resume", systemImage: "play.circle")
                }
            } else if case .failed = item.state {
                Button { manager.retry(item.videoId) } label: {
                    Label("Try Again", systemImage: "arrow.clockwise")
                }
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
                Text(Self.byteFormatter.string(fromByteCount: Int64(bytes)))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        case .queued:
            Text(isPaused ? "Paused" : "Waiting…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .downloading:
            VStack(alignment: .leading, spacing: 3) {
                if let fraction = progress?.fraction {
                    ProgressView(value: fraction)
                        .controlSize(.small)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                if let p = progress, p.downloaded > 0 {
                    let done = Self.byteFormatter.string(fromByteCount: p.downloaded)
                    if let total = p.total, total > 0 {
                        Text("\(done) of \(Self.byteFormatter.string(fromByteCount: total))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(done)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case .failed(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private func actionButton(_ item: Download, isPaused: Bool) -> some View {
        switch item.state {
        case .downloading:
            Button { manager.pause(item.videoId) } label: {
                Image(systemName: "pause.circle")
                    .font(.title3)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Pause download")
        case .queued where isPaused:
            Button { manager.resume(item.videoId) } label: {
                Image(systemName: "play.circle")
                    .font(.title3)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Resume download")
        case .failed:
            Button { manager.retry(item.videoId) } label: {
                Image(systemName: "arrow.clockwise.circle")
                    .font(.title3)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Retry download")
        default:
            EmptyView()
        }
    }
}

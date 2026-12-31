#if os(macOS)
import Foundation
import MatineeKit
import Observation

/// Saves videos for offline viewing: owns the `download` table and runs at most two downloads at a time through
/// its own worker, oldest first. Keeps the saved videos within Settings' "Downloads limit" and deletes a video once
/// it's watched to the end.
@MainActor @Observable final class DownloadManager {
    private static let maxRunning = 2

    /// Newest first.
    private(set) var items: [Download] = []
    private(set) var progress: [String: DownloadProgress] = [:]
    /// Downloads queued or running.
    var activeCount: Int { items.count { $0.state == .queued || $0.state == .downloading } }

    /// The running downloads together, by bytes; nil while none has a known total.
    var overallFraction: Double? {
        let known = items.filter { $0.state == .downloading }.compactMap { progress[$0.videoId] }.filter { $0.total != nil }
        let total = known.reduce(0) { $0 + ($1.total ?? 0) }
        guard total > 0 else { return nil }
        return min(Double(known.reduce(0) { $0 + min($1.downloaded, $1.total ?? 0) }) / Double(total), 1)
    }

    /// Set by the app: shows a short notice in the window.
    @ObservationIgnored var onNotice: ((String) -> Void)?
    /// Set by the app: the video in the player, which the limit never deletes.
    @ObservationIgnored var playing: (() -> String?)?

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let worker: WorkerClient
    @ObservationIgnored private let extras: DownloadExtras
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var running: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private lazy var storageLimit = DownloadLimit(
        store: store, directory: directory, playing: { [weak self] in self?.playing?() }
    ) { [weak self] ids, notice in
        guard let self else { return }
        if ids.allSatisfy({ self.delete($0) }) { self.onNotice?(notice) }
    }

    init(store: Store, worker: WorkerClient, sponsorBlock: SponsorBlockService?, directory: URL = DownloadFiles.directory) {
        self.store = store
        self.worker = worker
        self.extras = DownloadExtras(directory: directory, sponsorBlock: sponsorBlock)
        self.directory = directory
        let rows = (try? store.downloads()) ?? []
        items = DownloadQueue.requeueInterrupted(rows)
        for (old, new) in zip(rows, items) where old != new { try? store.upsertDownload(new) }
        startNext()
        storageLimit.enforce()
    }

    /// Queues the video, or only its sound. Already saved or on its way: nothing happens; failed before: tried again.
    func save(_ item: PlaybackItem, soundOnly: Bool = false) {
        let videoId = item.videoId
        guard VideoID.isValid(videoId) else { return }
        if let existing = items.first(where: { $0.videoId == videoId }) {
            let again = switch existing.state {
            case .failed: true
            case .done: LocalCopy.file(for: existing, in: directory) == nil   // the user removed the copy in Finder
            case .queued, .downloading: false
            }
            if again {
                update(videoId) { $0.state = .queued; $0.bytes = nil; $0.soundOnly = soundOnly }
                startNext()
            } else if existing.soundOnly != soundOnly {
                onNotice?(soundOnly ? "Already in Downloads with video" : "Already in Downloads as sound only")
            }
            return
        }
        let d = Download(item, soundOnly: soundOnly)
        items.insert(d, at: 0)
        try? store.upsertDownload(d)
        onNotice?(soundOnly ? "Saving the sound of “\(d.shownTitle)”" : "Saving “\(d.shownTitle)” for offline")
        startNext()
    }

    func retry(_ videoId: String) {
        guard let i = items.firstIndex(where: { $0.videoId == videoId }), case .failed = items[i].state else { return }
        update(videoId) { $0.state = .queued }
        startNext()
    }

    /// Stops a running download (the worker removes its partial files) and deletes the row and every file.
    @discardableResult func delete(_ videoId: String) -> Bool {
        guard items.contains(where: { $0.videoId == videoId }) else { return false }
        running.removeValue(forKey: videoId)?.cancel()
        extras.cancel(videoId)
        progress[videoId] = nil
        defer { startNext() }
        do {
            try DownloadFiles.removeAll(videoId: videoId, in: directory)
            try store.removeDownload(videoId: videoId)
            items.removeAll { $0.videoId == videoId }
            storageLimit.removed(videoId)
            return true
        } catch {
            let message = "Couldn't remove download: \(error.localizedDescription)"
            update(videoId) { $0.state = .failed(message) }
            onNotice?(message)
            return false
        }
    }

    /// The player finished `videoId` (watched to the end): its video is no longer needed. Saved sound stays.
    func watched(_ videoId: String) {
        guard let d = items.first(where: { $0.videoId == videoId }), d.state == .done, !d.soundOnly else { return }
        guard delete(videoId) else { return }
        onNotice?("Deleted watched “\(d.shownTitle)” from Downloads")
    }

    private func startNext() {
        // `items` is newest first, so the oldest queued row is the last one.
        while running.count < Self.maxRunning,
              let next = items.last(where: { $0.state == .queued && running[$0.videoId] == nil }) {
            start(next)
        }
    }

    private func start(_ item: Download) {
        let videoId = item.videoId
        update(videoId) { $0.state = .downloading }
        let worker = worker, directory = directory
        let quality = PlaybackItem.defaultMaxHeight
        let report: @Sendable (DownloadProgress) -> Void = { [weak self] value in
            Task { @MainActor in
                guard let self, self.running[videoId] != nil,
                      self.items.first(where: { $0.videoId == videoId })?.addedAt == item.addedAt else { return }
                self.progress[videoId] = value
            }
        }
        running[videoId] = Task {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let result = try await worker.download(videoId, to: directory, maxHeight: quality,
                                                       soundOnly: item.soundOnly, progress: report)
                try Task.checkCancellation()
                let file = DownloadFiles.file(videoId: videoId, soundOnly: item.soundOnly, in: directory)
                guard let size = LocalCopy.fileSize(file), size > 0 else {
                    throw WorkerError.failed("The saved file is empty or missing.")
                }
                finish(videoId) { d in
                    d.state = .done
                    d.bytes = Int(size)
                    if d.title.isEmpty { d.title = result.title ?? "" }
                    if d.channelName.isEmpty { d.channelName = result.channel ?? "" }
                    d.channelId = d.channelId ?? result.channelId
                    d.lengthSeconds = d.lengthSeconds ?? result.duration.flatMap {
                        $0 > 0 && $0 < Double(Int.max) ? Int($0) : nil
                    }
                }
                extras.save(videoId, tracks: item.soundOnly ? [] : result.subtitles)
                storageLimit.enforce(saved: videoId)
            } catch {
                guard !Task.isCancelled else { return }
                finish(videoId) { $0.state = .failed(Self.message(for: error)) }
            }
        }
    }

    private func finish(_ videoId: String, _ change: (inout Download) -> Void) {
        guard running.removeValue(forKey: videoId) != nil else { return }
        progress[videoId] = nil
        update(videoId, change)
        startNext()
    }

    private func update(_ videoId: String, _ change: (inout Download) -> Void) {
        guard let i = items.firstIndex(where: { $0.videoId == videoId }) else { return }
        change(&items[i])
        try? store.upsertDownload(items[i])
    }

    private static func message(for error: any Error) -> String {
        if case .failed(let message)? = error as? WorkerError { return String(message.prefix(200)) }
        return PlaybackFailure.classify(error).message
    }
}
#endif

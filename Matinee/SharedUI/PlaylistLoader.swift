import Foundation
import MatineeKit
import Observation

@MainActor protocol PlaylistPlayer: AnyObject {
    func open(_ items: [PlaybackItem], start: Int, title: String?) -> Int
    func appendToQueue(_ items: [PlaybackItem], token: Int)
    func isCurrentQueue(_ token: Int) -> Bool
    func adoptQueue(_ items: [PlaybackItem], at index: Int, title: String, token: Int) -> Int?
}

extension PlaylistPlayer {
    // Only the Mac player looks for a matching playlist after starting an individual video.
    func adoptQueue(_ items: [PlaybackItem], at index: Int, title: String, token: Int) -> Int? { nil }
}

/// Show the first page immediately, then keep filling the list and any queue started from it.
@MainActor @Observable
final class PlaylistLoader {
    private(set) var title: String?
    private(set) var channel: String?
    private(set) var rows: [EntryRow] = []
    private(set) var error: String?
    private(set) var isLoading = false
    /// True once every page has arrived.
    private(set) var finished = false

    private let store: Store
    private let worker: WorkerClient
    private let dearrow: DeArrowService
    let id: String

    private var entries: [ListedEntry] = []
    private var progress: [String: Double] = [:]
    private var branding: [String: Branding] = [:]
    private var pager = SearchPager()
    private var firstPageDone = false
    private var task: Task<Void, Never>?
    private var wantsPages = false
    private var openedAt = Date.now
    private weak var player: (any PlaylistPlayer)?
    private var queueToken: Int?
    private var queuedIDs: Set<String> = []
    private var pendingAttach: (videoId: String, token: Int)?
    private var attached = false

    private var queueIsCurrent: Bool {
        guard let queueToken else { return false }
        return player?.isCurrentQueue(queueToken) == true
    }

    init(store: Store, worker: WorkerClient, dearrow: DeArrowService, id: String, title: String?) {
        self.store = store
        self.worker = worker
        self.dearrow = dearrow
        self.id = id
        self.title = title
    }

    func play(from videoId: String, in player: any PlaylistPlayer) {
        guard let start = rows.firstIndex(where: { $0.id == videoId }) else { return }
        self.player = player
        queuedIDs = Set(rows.map(\.id))
        queueToken = player.open(rows.map(\.item), start: start, title: title)
    }

    /// The Mac may have started a single video before learning which playlist contains it.
    func attach(videoId: String, player: any PlaylistPlayer, token: Int) {
        self.player = player
        pendingAttach = (videoId, token)
        attached = true
        load()
    }

    func load() {
        wantsPages = true
        guard !finished else { return }
        isLoading = true
        guard task == nil else { return }
        error = nil
        task = Task {
            await run()
            guard !Task.isCancelled else { return }
            task = nil
            isLoading = false
        }
    }

    func refresh() async {
        stop()
        firstPageDone = false
        finished = false
        load()
        await task?.value
    }

    func cancel() {
        wantsPages = false
        guard !queueIsCurrent else { return }
        // A "more" request consumes a stateful iterator in the worker. Let the current page
        // arrive so reopening the list cannot skip it, but don't request another one.
        if !firstPageDone { stop() }
        isLoading = false
    }

    private func stop() {
        task?.cancel()
        task = nil
        pager.cancel()
        isLoading = false
    }

    /// Recomputes rows after new data or a DeArrow settings change.
    func rebuild() {
        rows = EntryRow.make(entries, branding: branding, progress: progress)
    }

    private func run() async {
        do {
            try Task.checkCancellation()
            if !firstPageDone {
                let token = pager.start()
                openedAt = .now
                let page = try await worker.list(.playlist(id), first: 100)
                guard !Task.isCancelled, let new = pager.received(page, token: token) else { return }
                if let t = page.title, !t.isEmpty { title = t }
                channel = page.channel
                firstPageDone = true
                entries = []
                received(new)
                finished = !pager.canLoadMore
                touch(count: finished ? entries.count : nil)
                let saved = await store.watched()
                try Task.checkCancellation()
                progress = saved
                rebuild()
            }
            while wantsPages || queueIsCurrent, let cursor = pager.cursor, let token = pager.loadMore() {
                let page = try await worker.more(cursor: cursor, n: 200)
                guard !Task.isCancelled, let new = pager.received(page, token: token) else { return }
                received(new)
                finished = !pager.canLoadMore
                if finished { touch(count: entries.count) }
            }
        } catch {
            guard !Task.isCancelled else { return }
            // The worker discards a cursor on failure. Retry with a fresh listing.
            pager.cancel()
            firstPageDone = false
            self.error = PlaybackFailure.describe(error, as: "Couldn't load the playlist")
        }
    }

    private func received(_ new: [ListedEntry]) {
        let videos = new.filter { $0.kind == .video }
        entries += videos
        rebuild()
        if let player, let queueToken, queueIsCurrent {
            // A refresh replaces the displayed rows, but must never duplicate the playing queue.
            let extra = rows.suffix(videos.count).filter { queuedIDs.insert($0.id).inserted }
            if !extra.isEmpty { player.appendToQueue(extra.map(\.item), token: queueToken) }
        }
        if let a = pendingAttach, let index = rows.firstIndex(where: { $0.id == a.videoId }) {
            pendingAttach = nil
            guard let token = player?.adoptQueue(rows.map(\.item), at: index, title: title ?? "", token: a.token)
            else { wantsPages = false; return }
            queuedIDs = Set(rows.map(\.id))
            queueToken = token
        }
        let dearrow = dearrow, ids = videos.map(\.id)
        guard !ids.isEmpty else { return }
        Task { [weak self] in
            let result = await dearrow.branding(for: ids)
            self?.branding.merge(result) { $1 }
            self?.rebuild()
        }
    }

    private func touch(count: Int?) {
        guard !attached else { return }
        // Both pages describe a single open. A late count must not revive a deleted recent.
        let playlist = RecentPlaylist(id: id, title: title ?? id, channelName: channel, videoCount: count, openedAt: openedAt)
        try? store.touchPlaylist(playlist)
    }
}

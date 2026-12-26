import Foundation

/// Resolves at most one likely-next video ahead of a tap, paced so YouTube sees at most ~1 request/s.
/// Cancels any earlier speculative request as soon as a newer target arrives or another video starts. A tap on the
/// video being prefetched joins that request (`stream(for:)`): two requests for one video would compete for the
/// embedded Python and each take twice as long.
public actor StreamPrefetcher {
    private let minSpacing: Duration
    private let onPrefetched: (@Sendable (Int) -> Void)?

    private let worker: WorkerClient
    private let cache: HLSStreamCache
    private let hasLocalCopy: @Sendable (String) -> Bool
    private var lastRequestAt: ContinuousClock.Instant?
    private struct Prefetch {
        let id: String
        let token: UUID
        let task: Task<HLSStream?, Never>
        var sent = false
    }
    private var active: Prefetch?

    public init(worker: WorkerClient, cache: HLSStreamCache, hasLocalCopy: @escaping @Sendable (String) -> Bool,
                minSpacing: Duration = .milliseconds(1200), onPrefetched: (@Sendable (Int) -> Void)? = nil) {
        self.worker = worker
        self.cache = cache
        self.hasLocalCopy = hasLocalCopy
        self.minSpacing = minSpacing
        self.onPrefetched = onPrefetched
    }

    /// Cancels the in-flight speculative resolve, unless it is for `keeping` (the video just tapped).
    public func cancel(keeping: String? = nil) {
        guard let active, active.id != keeping else { return }
        active.task.cancel()
        self.active = nil
    }

    /// Pre-resolves `videoId` if it isn't downloaded or freshly cached.
    public func prefetch(_ videoId: String) {
        guard VideoID.isValid(videoId), active?.id != videoId, worker.pause?.isActive != true else { return }
        cancel()
        guard !hasLocalCopy(videoId), cache.get(videoId) == nil else { return }
        let token = UUID()
        let task = Task { await run(videoId, token: token) }
        active = Prefetch(id: videoId, token: token, task: task)
    }

    /// The stream for a tap: the cache, else the speculative request already under way for this video, else a new
    /// request (not paced: the user asked for it).
    public func stream(for videoId: String) async throws -> HLSStream {
        try Task.checkCancellation()
        if let cached = cache.get(videoId) { return cached }
        if let active, active.id == videoId, active.sent {
            let result = await active.task.value
            try Task.checkCancellation()
            if let result { return result }
        } else {
            // A tap must never wait for the pacing delay of a speculative fetch.
            cancel()
        }
        let hls = try await worker.hls(videoId)
        try Task.checkCancellation()
        cache.set(hls, for: videoId)
        return hls
    }

    private func run(_ videoId: String, token: UUID) async -> HLSStream? {
        defer {
            // A → B → A can have two tasks for the same ID while the first cancellation unwinds.
            if active?.token == token { active = nil }
        }
        if let last = lastRequestAt {
            let elapsed = ContinuousClock.now - last
            if elapsed < minSpacing {
                try? await Task.sleep(for: minSpacing - elapsed)
            }
        }
        guard !Task.isCancelled, active?.token == token, !hasLocalCopy(videoId) else { return nil }
        if let cached = cache.get(videoId) { return cached }
        active?.sent = true
        lastRequestAt = .now
        let start = ContinuousClock.now
        do {
            let hls = try await worker.hls(videoId)
            try Task.checkCancellation()
            cache.set(hls, for: videoId)
            onPrefetched?(Int((ContinuousClock.now - start) / .milliseconds(1)))
            return hls
        } catch {
            return nil   // best effort only; the tap's own request surfaces any real error
        }
    }
}

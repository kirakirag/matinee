import Foundation
import MatineeKit
import Observation
import OSLog

/// For You: the videos YouTube suggests next to your recent history, ranked together on the device (Recommender), then
/// reweighted by how much their titles are like what you watched (TitleSimilarity, an on-device model).
/// Lists come from RelatedService's cache when fresh, so only new or stale history items cost a request.
/// With "Local AI ranking" (LocalModels) the list shows as above at once, then is refined in the background: e5
/// reweights by title and description instead of Apple's title model, and the JevK5 judge re-sorts the top 40.
@MainActor @Observable
final class ForYouModel {
    /// Settings' "Up next and For You" on the Mac; on by default.
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: "recommendations") as? Bool ?? true }
    /// Candidates the judge reads.
    private static let judged = 40
    private static let log = Logger(subsystem: "local.kirakirag.matinee", category: "ForYou")

    private(set) var rows: [EntryRow] = []
    private(set) var isLoading = false
    /// Lists fetched or read so far, of `seedTotal`.
    private(set) var loaded = 0
    private(set) var seedTotal = 0
    private(set) var hasHistory = true
    private(set) var error: String?
    /// "Refining…" while the local models work on the list already shown.
    private(set) var isRefining = false
    let session: RecommendationSession
    let rankingText: RecommendationText
    /// Set by the app: "Local AI ranking"'s models.
    @ObservationIgnored var localModels: LocalModels?
    /// Set by the app: subscribed channels count less (the feed has them).
    @ObservationIgnored var subscriptions: Subscriptions?
    /// Set by the app: a video is playing or loading, so background ranking waits (the GPU work could stutter it).
    @ObservationIgnored var isPlaying: (() -> Bool)?
    /// Set by iOS's view: whether it's on screen.
    @ObservationIgnored var isVisible = false

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let related: RelatedService
    @ObservationIgnored private let dearrow: DeArrowService
    @ObservationIgnored private let onContent: ((Int) -> Void)?
    /// Caches each title's vector, in memory and in the store across launches.
    @ObservationIgnored private let similarity: TitleSimilarity
    @ObservationIgnored private var profile = RecommendationProfile.empty
    private var seeds: [String] { profile.seeds }
    private var dismissals: [Dismissal] { session.dismissals }
    @ObservationIgnored private var lists: [String: [ListedEntry]] = [:]
    @ObservationIgnored private var candidates: [(id: String, title: String)] = []
    @ObservationIgnored private var ranked: [ListedEntry] = []
    @ObservationIgnored private var branding: [String: Branding] = [:]
    /// Only iOS shows it.
    @ObservationIgnored private var progress: [String: Double] = [:]
    /// Apple's title model's affinity, the fallback; `e5Affinity` replaces it while local AI ranking has one.
    @ObservationIgnored private var affinity: [String: Double] = [:]
    @ObservationIgnored private var e5Affinity: [String: Double]?
    /// The judge's order of its top 40, put first; for the profile it was made for.
    @ObservationIgnored private var judgedOrder: [String] = []
    @ObservationIgnored private var refineTask: Task<Void, Never>?

    init(store: Store, related: RelatedService, dearrow: DeArrowService, undoDuration: Duration? = nil,
         onContent: ((Int) -> Void)? = nil) {
        self.store = store
        self.related = related
        self.dearrow = dearrow
        self.onContent = onContent
        session = RecommendationSession(store: store, undoDuration: undoDuration)
        rankingText = RecommendationText(store: store)
        similarity = TitleSimilarity(store: store)
        session.onEdit = { [weak self] in self?.feedbackChanged() }
    }

    /// Ranks again from the current history; lists still fresh come from the cache. Opening For You (`force` false)
    /// re-ranks only when a watch, an import or a dismissal changed the profile since the last ranking: running the
    /// models again on every visit would cost a judge run per key press when switching sections quickly.
    @discardableResult func load(force: Bool = false) -> Task<Void, Never>? {
        guard Self.isEnabled else { return nil }
        return session.load(force: force) { [self] savedProfile in
            await run(savedProfile)
            return error == nil && !rows.isEmpty
        }
    }

    func reloadProgress() async {
        progress = await store.watched()
        rebuild()
    }

    private func run(_ savedProfile: RecommendationProfile) async {
        stopRefining()
        isLoading = true
        defer { isLoading = false }
        error = nil
        #if os(iOS)
        progress = await store.watched()
        guard !Task.isCancelled else { return }
        #endif
        profile = savedProfile
        affinity = [:]
        e5Affinity = nil
        judgedOrder = []
        hasHistory = !seeds.isEmpty
        lists = [:]
        loaded = 0
        seedTotal = seeds.count
        await fetchLists()
        guard !Task.isCancelled else { return }
        if lists.isEmpty, !seeds.isEmpty { error = Self.loadError }
        candidates = profile.candidates(in: lists)
        await learn()
        guard !Task.isCancelled else { return }
        isLoading = false
        let result = await dearrow.branding(for: ranked.map(\.id))
        guard !Task.isCancelled else { return }
        branding = result
        rebuild()
        refine()
    }

    /// One seed's list arrived, or couldn't be fetched; rows fill in as they do.
    private func received(_ list: [ListedEntry]?, for id: String) {
        loaded += 1
        if let list { lists[id] = list }
        rank()
    }

    #if os(macOS)
    private static let loadError = "Couldn't load recommendations. Check the connection and press ⌘R."

    /// Four at once: what the list worker runs in parallel.
    private func fetchLists() async {
        let related = related, seeds = seeds
        await withTaskGroup(of: (String, [ListedEntry]?).self) { group in
            var next = 0
            func start() {
                guard !Task.isCancelled, next < seeds.count else { return }
                let id = seeds[next]
                next += 1
                group.addTask { (id, try? await related.related(id)) }
            }
            for _ in 0..<4 { start() }
            for await (id, list) in group {
                guard !Task.isCancelled else { return }
                received(list, for: id)
                start()
            }
        }
    }
    #else
    private static let loadError = "Couldn't load recommendations."

    /// Cached lists at once, the rest one at a time, about a second apart.
    private func fetchLists() async {
        var uncached: [String] = []
        for id in seeds {
            guard !Task.isCancelled else { return }
            let cached = await Task.detached { [store] in try? store.related(videoId: id) }.value
            if let cached, Date.now.timeIntervalSince(cached.fetchedAt) < 14 * 86400 {
                lists[id] = cached.entries
                loaded += 1
            } else {
                uncached.append(id)
            }
        }
        if !lists.isEmpty { rank() }
        for (i, id) in uncached.enumerated() {
            if i > 0 { try? await Task.sleep(for: .milliseconds(1100)) }
            guard !Task.isCancelled else { return }
            let list = try? await related.related(id)
            guard !Task.isCancelled else { return }
            received(list, for: id)
        }
    }
    #endif

    /// The title model from the history (liked) and the dismissals (disliked), then a new ranking.
    private func learn() async {
        let key = profileKey
        let result = await similarity.affinity(history: profile.titles, candidates: candidates,
                                               disliked: dismissals.map { ($0.videoId, $0.title) })
        guard !Task.isCancelled, key == profileKey else { return }
        affinity = result
        rank()
    }

    private func rank() {
        ranked = profile.rank(lists: lists, subscribed: subscriptions?.ids ?? [], dismissals: dismissals,
                              affinity: affinity, e5Affinity: LocalModels.isEnabled ? e5Affinity : nil,
                              judgedOrder: judgedOrder)
        rebuild()
    }

    /// Rows after new data or a DeArrow settings change.
    func rebuild() {
        rows = EntryRow.make(ranked, branding: branding, progress: progress)
        onContent?(rows.count)
    }

    private func feedbackChanged() {
        stopRefining()
        rank()
        guard !isLoading else { return }
        let key = profileKey
        Task {
            await learn()
            if key == profileKey { refine() }
        }
    }

    // MARK: Local AI ranking

    /// "Local AI ranking" turned on or off in Settings, or its models arrived: off drops back to the title model at once.
    func localModelsChanged() {
        if LocalModels.isEnabled {
            refine()
        } else {
            stopRefining()
            e5Affinity = nil
            judgedOrder = []
            rank()
        }
    }

    func stopRefining() {
        // Keep the handle until the next run can await teardown of the old models.
        refineTask?.cancel()
        isRefining = false
    }

    /// The profile a refinement was made for: the seeds and the dismissals. Results for another are dropped.
    private var profileKey: [String] { seeds + ["|"] + dismissals.map(\.videoId) }

    /// iOS also stops for a video that starts meanwhile.
    private func checkWanted() throws {
        try Task.checkCancellation()
        #if os(iOS)
        if isPlaying?() ?? false { throw CancellationError() }
        #endif
    }

    /// Descriptions → e5 affinity → re-rank → judge → re-sort, in the background, over the list already shown.
    func refine() {
        guard let models = localModels, !seeds.isEmpty, !ranked.isEmpty,
              models.mayRun(LocalModels.e5, isPlaying: isPlaying?() ?? false) else { return }
        let previous = refineTask
        stopRefining()
        isRefining = true
        models.lastSkipReason = nil
        let key = profileKey
        refineTask = Task {
            // One at a time: a cancelled run may still be loading the judge, and two 8 GB loads mustn't overlap.
            await previous?.value
            defer {
                LocalModels.clearGPUCache()
                if !Task.isCancelled, profileKey == key { isRefining = false }
            }
            let start = ContinuousClock.now
            func elapsed() -> String { String(format: "%.1f s", (ContinuousClock.now - start) / .seconds(1)) }
            do {
                try checkWanted()
                // 1. Descriptions for the history and the top candidates.
                let descriptions = try await rankingText.descriptions(seeds: seeds, ranked: ranked)
                try checkWanted()
                Self.log.info("refine: \(descriptions.count) descriptions known at \(elapsed(), privacy: .public)")
                // 2. e5 over every candidate, the history and the dismissals.
                let titles = Dictionary((profile.titles + candidates + dismissals.map { ($0.videoId, $0.title) }).map { ($0.0, $0.1) }) { a, _ in a }
                let embedder = E5Embedder(directory: models.directory(LocalModels.e5), batchSize: LocalModels.batchSize)
                let vectors = try await rankingText.e5Vectors(titles: titles, descriptions: descriptions, embedder: embedder)
                await embedder.unload()   // it holds 2 GB on the Mac
                try Task.checkCancellation()
                guard profileKey == key, LocalModels.isEnabled else { return }
                let pick = { (ids: [String]) in ids.compactMap { id in vectors[id].map { (id: id, vector: $0) } } }
                e5Affinity = VectorSimilarity.affinity(history: pick(seeds), candidates: pick(candidates.map(\.id)),
                                                       disliked: pick(dismissals.map(\.videoId)))
                rank()   // the previous judged order stays on top until the new verdicts arrive
                Self.log.info("refine: e5 over \(vectors.count) videos, re-ranked at \(elapsed(), privacy: .public)")
                // 3. The judge on the new top 40.
                guard models.mayRun(LocalModels.judge, isPlaying: isPlaying?() ?? false) else { return }
                let top = Array(ranked.prefix(Self.judged))
                let prompt = JudgePrompt.profile(
                    subscriptions: (subscriptions?.channels ?? []).map(\.name),
                    recent: profile.recent.map { h in
                        (h.title, h.channelName, h.lengthSeconds.flatMap { $0 > 0 ? h.positionSeconds / Double($0) : nil })
                    },
                    dismissed: dismissals.map(\.title))
                let logits = try await JevJudge(directory: models.directory(LocalModels.judge)).logits(
                    profile: prompt, candidates: top.map { ($0.id, $0.title, $0.channel ?? "", $0.duration) })
                try Task.checkCancellation()
                guard profileKey == key, LocalModels.isEnabled else { return }
                judgedOrder = JudgeFusion.resort(top.map(\.id), logits: logits)
                rank()
                Self.log.info("refine: judged \(logits.count) at \(elapsed(), privacy: .public)")
            } catch {
                // Cancelled, or a model failed: the list stays as it is (title model or e5 without the judge).
                if !(error is CancellationError) { models.lastSkipReason = error.localizedDescription }
                Self.log.info("refine: stopped (\(String(describing: error), privacy: .private)) at \(elapsed(), privacy: .public)")
            }
        }
    }
}

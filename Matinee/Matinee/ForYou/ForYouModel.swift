import CoreGraphics
import Foundation
import MatineeKit
import Observation
import OSLog

/// For You: the videos YouTube suggests next to your recent history, ranked together on the Mac (Recommender), then
/// reweighted by how much their titles are like what you watched (TitleSimilarity, an on-device model).
/// Lists come from RelatedService's cache when fresh, so only new or stale history items cost a request.
/// With "Local AI ranking" (LocalModels) the list shows as above at once, then is refined in the background: e5
/// reweights by title and description instead of Apple's title model, and the JevK5 judge re-sorts the top 40.
@MainActor @Observable
final class ForYouModel {
    /// Settings' "Up next and For You"; on by default.
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: "recommendations") as? Bool ?? true }
    /// At once: the list worker runs four requests in parallel.
    private static let parallel = 4

    private(set) var rows: [SearchRow] = []
    private(set) var isLoading = false
    /// Lists fetched or read so far, of `seedTotal`.
    private(set) var loaded = 0
    private(set) var seedTotal = 0
    private(set) var hasHistory = true
    private(set) var error: String?
    /// "Refining…" while the local models work on the list already shown.
    private(set) var isRefining = false
    /// Set by the app: "Local AI ranking"'s models, and the worker's paced description fetch.
    @ObservationIgnored var localModels: LocalModels?
    let rankingText: RecommendationText
    /// Set by the app: subscribed channels count less (the feed has them).
    @ObservationIgnored var subscriptions: Subscriptions?

    @ObservationIgnored private let related: RelatedService
    @ObservationIgnored private let dearrow: DeArrowService
    let session: RecommendationSession
    @ObservationIgnored private var profile = RecommendationProfile.empty
    private var seeds: [String] { profile.seeds }
    @ObservationIgnored private var lists: [String: [ListedEntry]] = [:]
    @ObservationIgnored private var ranked: [ListedEntry] = []
    @ObservationIgnored private var branding: [String: Branding] = [:]
    @ObservationIgnored private var affinity: [String: Double] = [:]
    private var dismissals: [Dismissal] { session.dismissals }
    @ObservationIgnored private var candidates: [(id: String, title: String)] = []
    /// Caches each title's vector, in memory and in the store across launches.
    @ObservationIgnored private let similarity: TitleSimilarity
    /// Apple's title model's affinity, the fallback; `e5Affinity` replaces it while local AI ranking has one.
    @ObservationIgnored private var e5Affinity: [String: Double]?
    /// The judge's order of its top 40, put first; for the profile it was made for.
    @ObservationIgnored private var judgedOrder: [String] = []
    @ObservationIgnored private var refineTask: Task<Void, Never>?
    @ObservationIgnored private var embedder: E5Embedder?
    /// Set by the app: a video is playing or loading, so background ranking waits (the GPU work could stutter it).
    @ObservationIgnored var isPlaying: (() -> Bool)?
    @ObservationIgnored private var awayTimer: Timer?
    /// While a background ranking runs: stops it as soon as the Mac is used again.
    @ObservationIgnored private var returnWatch: Timer?
    /// No keyboard, mouse or trackpad input on the Mac, in any app, for this long counts as away.
    private static let idleSeconds: Double = 600
    /// The setting as last seen, to act on changes made in Settings while For You isn't on screen.
    @ObservationIgnored private var localEnabled = LocalModels.isEnabled
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    /// Candidates the judge reads.
    private static let judged = 40

    init(store: Store, related: RelatedService, dearrow: DeArrowService) {
        session = RecommendationSession(store: store)
        rankingText = RecommendationText(store: store)
        self.related = related
        self.dearrow = dearrow
        similarity = TitleSimilarity(store: store)
        session.onEdit = { [weak self] in self?.feedbackChanged() }
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, LocalModels.isEnabled != self.localEnabled else { return }
                self.localEnabled = LocalModels.isEnabled
                self.localModelsChanged()
            }
        }
    }

    /// Keeps For You ranked while the Mac isn't in use: once there's been no input on it for 10 minutes and no video
    /// is playing, a changed profile (a watch, an import, a dismissal) is ranked again in the background, so opening
    /// For You finds it ready. Never while you're using the Mac. Checked every minute while Matinee runs (it keeps
    /// running with its window closed).
    func startBackgroundRanking() {
        guard awayTimer == nil else { return }
        awayTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.rankIfAway() }
        }
        awayTimer?.tolerance = 20
    }

    private func rankIfAway() {
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard Self.isEnabled, idle >= Self.idleSeconds, !(isPlaying?() ?? false), !session.isRunning else { return }
        Logger(subsystem: "local.kirakirag.matinee", category: "ForYou")
            .info("background: Mac idle \(Int(idle), privacy: .public) s, checking the profile")
        load()   // a no-op when nothing changed since the last ranking
        returnWatch?.invalidate()
        returnWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopIfBack() }
        }
    }

    /// Back at the Mac during a background ranking: stop now and finish in the next idle period.
    private func stopIfBack() {
        guard session.isRunning || isRefining else {
            returnWatch?.invalidate()
            returnWatch = nil
            return
        }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard idle < 5 else { return }
        session.cancel()
        stopRefining()
        returnWatch?.invalidate()
        returnWatch = nil
    }

    /// Ranks again from the current history; lists still fresh come from the cache. Opening For You (`force` false)
    /// re-ranks only when a watch, an import or a dismissal changed the profile since the last ranking: running the
    /// models again on every visit would cost a judge run per key press when switching sections quickly. ⌘R forces it.
    func load(force: Bool = false) {
        guard Self.isEnabled else { return }
        session.load(force: force) { [self] savedProfile in
            await run(savedProfile)
            return error == nil && !rows.isEmpty
        }
    }

    private func run(_ savedProfile: RecommendationProfile) async {
        stopRefining()
        isLoading = true
        defer { isLoading = false }
        error = nil
        profile = savedProfile
        affinity = [:]
        e5Affinity = nil
        judgedOrder = []
        hasHistory = !seeds.isEmpty
        lists = [:]
        loaded = 0
        seedTotal = seeds.count
        let related = related, seeds = seeds
        await withTaskGroup(of: (String, [ListedEntry]?).self) { group in
            var next = 0
            func start() {
                guard !Task.isCancelled, next < seeds.count else { return }
                let id = seeds[next]
                next += 1
                group.addTask { (id, try? await related.related(id)) }
            }
            for _ in 0..<Self.parallel { start() }
            for await (id, list) in group {
                guard !Task.isCancelled else { return }
                loaded += 1
                if let list { lists[id] = list }
                rank()   // rows fill in as lists arrive
                start()
            }
        }
        guard !Task.isCancelled else { return }
        if lists.isEmpty, !seeds.isEmpty { error = "Couldn't load recommendations. Check the connection and press ⌘R." }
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

    // MARK: Local AI ranking

    /// "Local AI ranking" turned on or off in Settings, or its models arrived: off drops back to the title model at once.
    func localModelsChanged() {
        if LocalModels.isEnabled {
            refine()
        } else {
            stopRefining()
            e5Affinity = nil
            judgedOrder = []
            embedder = nil
            rank()
        }
    }

    private func stopRefining() {
        // Keep the handle until the next run can await teardown of the old models.
        refineTask?.cancel()
        isRefining = false
    }

    /// The profile a refinement was made for: the seeds and the dismissals. Results for another are dropped.
    private var profileKey: [String] { seeds + ["|"] + dismissals.map(\.videoId) }

    /// Descriptions → e5 affinity → re-rank → judge → re-sort, in the background, over the list already shown.
    private func refine() {
        guard LocalModels.isEnabled, let models = localModels, models.state == .ready, !seeds.isEmpty, !ranked.isEmpty else {
            return
        }
        let previous = refineTask
        stopRefining()
        isRefining = true
        let key = profileKey
        let e5Dir = models.directory(LocalModels.e5), judgeDir = models.directory(LocalModels.judge)
        if embedder == nil { embedder = E5Embedder(directory: e5Dir) }
        let embedder = embedder!
        refineTask = Task {
            // One at a time: a cancelled run may still be loading the judge, and two 8 GB loads mustn't overlap.
            await previous?.value
            defer { if !Task.isCancelled, profileKey == key { isRefining = false } }
            let log = Logger(subsystem: "local.kirakirag.matinee", category: "ForYou"), start = ContinuousClock.now
            func elapsed() -> String { String(format: "%.1f s", (ContinuousClock.now - start) / .seconds(1)) }
            do {
                try Task.checkCancellation()
                // 1. Descriptions for the history and the top candidates, at most 60 fetched.
                let descriptions = try await rankingText.descriptions(seeds: seeds, ranked: ranked)
                try Task.checkCancellation()
                log.info("refine: \(descriptions.count) descriptions known at \(elapsed(), privacy: .public)")
                // 2. e5 over every candidate, the history and the dismissals.
                let titles = Dictionary((profile.titles + candidates + dismissals.map { ($0.videoId, $0.title) }).map { ($0.0, $0.1) }) { a, _ in a }
                let vectors = try await rankingText.e5Vectors(titles: titles, descriptions: descriptions, embedder: embedder)
                try Task.checkCancellation()
                guard profileKey == key else { return }
                let pick = { (ids: [String]) in ids.compactMap { id in vectors[id].map { (id: id, vector: $0) } } }
                let affinity = VectorSimilarity.affinity(history: pick(seeds), candidates: pick(candidates.map(\.id)),
                                                         disliked: pick(dismissals.map(\.videoId)))
                e5Affinity = affinity
                rank()   // the previous judged order stays on top until the new verdicts arrive
                log.info("refine: e5 over \(vectors.count) videos, re-ranked at \(elapsed(), privacy: .public)")
                // 3. The judge on the new top 40.
                let top = Array(ranked.prefix(Self.judged))
                let prompt = JudgePrompt.profile(
                    subscriptions: (subscriptions?.channels ?? []).map(\.name),
                    recent: profile.recent.map { h in
                        (h.title, h.channelName, h.lengthSeconds.flatMap { $0 > 0 ? h.positionSeconds / Double($0) : nil })
                    },
                    dismissed: dismissals.map(\.title))
                let judge = JevJudge(directory: judgeDir)
                let logits = try await judge.logits(profile: prompt, candidates: top.map {
                    ($0.id, $0.title, $0.channel ?? "", $0.duration)
                })
                try Task.checkCancellation()
                guard profileKey == key, LocalModels.isEnabled else { return }
                judgedOrder = JudgeFusion.resort(top.map(\.id), logits: logits)
                rank()
                log.info("refine: judged \(logits.count) at \(elapsed(), privacy: .public)")
            } catch {
                log.info("refine: stopped (\(String(describing: error), privacy: .private)) at \(elapsed(), privacy: .public)")
                // Cancelled, or a model failed: the list stays as it is (title model or e5 without the judge).
            }
        }
    }

    /// "Not interested" (`x`), or the whole channel (⇧X): gone at once, and similar titles rank lower from now on.
    func dismiss(_ row: SearchRow, channel: Bool) {
        session.dismiss(row.entry, hideChannel: channel)
    }

    /// Takes back the newest dismissal this session; false when there's none.
    @discardableResult func undoDismiss() -> Bool {
        session.undo()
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

    /// Rows after new data or a DeArrow settings change.
    func rebuild() {
        let defaults = UserDefaults.standard
        let useTitles = defaults.object(forKey: "dearrowTitles") as? Bool ?? true
        let useThumbnails = defaults.object(forKey: "dearrowThumbnails") as? Bool ?? true
        rows = ranked.map { e in
            let b = branding[e.id]
            return SearchRow(entry: e, title: (useTitles ? b?.title : nil) ?? e.title,
                             thumbnail: useThumbnails ? b?.thumbnailTime.flatMap { DeArrow.thumbnailURL(videoId: e.id, time: $0) } : nil,
                             progress: nil, subscribed: false)
        }
    }
}

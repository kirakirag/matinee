import MatineeKit
import Observation
import os
import SwiftUI

struct ForYouRowItem: Identifiable, Equatable {
    let entry: ListedEntry
    let title: String
    let thumbnail: URL?
    let progress: Double?
    var id: String { entry.id }
}

/// On-device For You ranking:
/// - Always shows the fast title-model ranking immediately (`RelatedService` 14-day cache → `Recommender` → `TitleSimilarity`).
/// - When the opt-in "Local AI ranking" setting is enabled and models are ready, refines in the background:
///   paced descriptions → `multilingual-e5-small` (`VectorSimilarity`) → `JevK5-chat-mlx-4bit` (`JudgePrompt` / `JudgeFusion`),
///   guarded by `LocalInferencePolicy` (never while playing, thermal state, Low Power Mode, available RAM, Simulator).
///   Both models are released and MLX's cache is cleared after every run.
@MainActor @Observable
final class ForYouModel {
    private static let log = Logger(subsystem: "local.kirakirag.matinee.ios", category: "ForYou")
    private static let judgedCount = 40
    private static let minRequestGap: Duration = .milliseconds(1100)

    private(set) var rows: [ForYouRowItem] = []
    private(set) var isLoading = false
    private(set) var isRefining = false
    private(set) var loaded = 0
    private(set) var seedTotal = 0
    private(set) var hasHistory = true
    private(set) var error: String?
    let session: RecommendationSession
    @ObservationIgnored var isVisible = false

    @ObservationIgnored var localModels: LocalModels?
    let rankingText: RecommendationText
    @ObservationIgnored var isPlaying: (() -> Bool)?

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let related: RelatedService
    @ObservationIgnored private let dearrow: DeArrowService
    @ObservationIgnored private let similarity: TitleSimilarity
    @ObservationIgnored private var subscriptions: Subscriptions?
    @ObservationIgnored private var refineTask: Task<Void, Never>?
    @ObservationIgnored private var profile = RecommendationProfile.empty
    private var seeds: [String] { profile.seeds }
    @ObservationIgnored private var lists: [String: [ListedEntry]] = [:]
    @ObservationIgnored private var ranked: [ListedEntry] = []
    @ObservationIgnored private var branding: [String: Branding] = [:]
    @ObservationIgnored private var progress: [String: Double] = [:]
    @ObservationIgnored private var affinity: [String: Double] = [:]
    @ObservationIgnored private var e5Affinity: [String: Double]?
    @ObservationIgnored private var judgedOrder: [String] = []
    private var dismissals: [Dismissal] { session.dismissals }
    @ObservationIgnored private var candidates: [(id: String, title: String)] = []

    private var profileKey: [String] { seeds + ["|"] + dismissals.map(\.videoId) }

    init(store: Store, related: RelatedService, dearrow: DeArrowService, subscriptions: Subscriptions) {
        self.store = store
        session = RecommendationSession(store: store, undoDuration: .seconds(5))
        rankingText = RecommendationText(store: store)
        self.related = related
        self.dearrow = dearrow
        self.subscriptions = subscriptions
        self.similarity = TitleSimilarity(store: store)
        session.onEdit = { [weak self] in self?.feedbackChanged() }
    }

    func load(force: Bool = false) async {
        await session.load(force: force) { [self] savedProfile in
            await run(savedProfile)
            return error == nil && !rows.isEmpty
        }.value
    }

    func reloadProgress() async {
        let store = self.store
        progress = await Task.detached { (try? store.progress()) ?? [:] }.value
        rebuild()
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

    func rebuild() {
        let defaults = UserDefaults.standard
        let useTitles = defaults.object(forKey: "dearrowTitles") as? Bool ?? true
        let useThumbnails = defaults.object(forKey: "dearrowThumbnails") as? Bool ?? true
        rows = ranked.map { e in
            let b = branding[e.id]
            return ForYouRowItem(
                entry: e,
                title: (useTitles ? b?.title : nil) ?? e.title,
                thumbnail: useThumbnails ? b?.thumbnailTime.flatMap { DeArrow.thumbnailURL(videoId: e.id, time: $0) } : nil,
                progress: progress[e.id]
            )
        }
        PerfLog.markFirstContent(source: "forYou", count: rows.count)
    }

    private func run(_ savedProfile: RecommendationProfile) async {
        stopRefining()
        isLoading = true
        defer { isLoading = false }
        error = nil
        let store = self.store
        progress = await Task.detached { (try? store.progress()) ?? [:] }.value
        guard !Task.isCancelled else { return }
        profile = savedProfile
        affinity = [:]
        e5Affinity = nil
        judgedOrder = []
        hasHistory = !seeds.isEmpty
        lists = [:]
        loaded = 0
        seedTotal = seeds.count

        // Cached seeds fill in immediately with zero delay; uncached seeds are paced 1 at a time (~1 req/s).
        var uncached: [String] = []
        for id in seeds {
            guard !Task.isCancelled else { return }
            let cached = await Task.detached { try? store.related(videoId: id) }.value
            if let cached, Date.now.timeIntervalSince(cached.fetchedAt) < 14 * 86400 {
                lists[id] = cached.entries
                loaded += 1
            } else {
                uncached.append(id)
            }
        }
        if !lists.isEmpty { rank() }

        for (i, id) in uncached.enumerated() {
            guard !Task.isCancelled else { return }
            if i > 0 { try? await Task.sleep(for: Self.minRequestGap) }
            guard !Task.isCancelled else { return }
            if let list = try? await related.related(id) {
                lists[id] = list
            }
            guard !Task.isCancelled else { return }
            loaded += 1
            rank()
        }

        if lists.isEmpty && !seeds.isEmpty {
            error = "Couldn't load recommendations."
        }

        candidates = profile.candidates(in: lists)
        await learn()
        guard !Task.isCancelled else { return }
        isLoading = false
        if !ranked.isEmpty {
            let result = await dearrow.branding(for: ranked.map(\.id))
            guard !Task.isCancelled else { return }
            branding = result
            rebuild()
        }
        refine()
    }

    private func learn() async {
        let key = profileKey
        let result = await similarity.affinity(
            history: profile.titles,
            candidates: candidates,
            disliked: dismissals.map { ($0.videoId, $0.title) }
        )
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

    // MARK: Local AI ranking (background refinement)

    func refine() {
        guard let models = localModels, !seeds.isEmpty, !ranked.isEmpty else { return }
        if case .skip(let reason) = LocalModels.policy(
            isPlayingVideo: isPlaying?() ?? false,
            modelsReady: models.state == .ready,
            requiredMemoryBytes: LocalModels.e5RequiredMemoryBytes
        ) {
            if LocalModels.isEnabled && models.state == .ready {
                models.lastSkipReason = reason.message
                Self.log.info("refine skipped: \(reason.message, privacy: .public)")
            }
            return
        }

        let previous = refineTask
        stopRefining()
        isRefining = true
        models.lastSkipReason = nil
        let key = profileKey
        let e5Dir = models.directory(LocalModels.e5)
        let judgeDir = models.directory(LocalModels.judge)

        refineTask = Task {
            await previous?.value
            defer {
                LocalModels.clearGPUCache()
                if !Task.isCancelled, self.profileKey == key { self.isRefining = false }
            }
            let start = PerfLog.now()
            do {
                try Task.checkCancellation()
                guard !(self.isPlaying?() ?? false) else { return }

                // 1. Descriptions for seeds + top candidates (paced 1 s apart by worker, capped at 60).
                let descriptions = try await rankingText.descriptions(seeds: seeds, ranked: ranked)
                try Task.checkCancellation()
                guard !(self.isPlaying?() ?? false) else { return }

                // 2. e5-small over history, candidates, and dismissals; released right after.
                LocalModels.configureMemoryLimit()
                let titles = Dictionary((profile.titles + candidates + dismissals.map { ($0.videoId, $0.title) }).map { ($0.0, $0.1) }) { a, _ in a }
                let embedder = E5Embedder(directory: e5Dir, batchSize: 16)
                let vectors = try await rankingText.e5Vectors(titles: titles, descriptions: descriptions, embedder: embedder)
                await embedder.unload()
                try Task.checkCancellation()
                guard profileKey == key, LocalModels.isEnabled else { return }

                let pick = { (ids: [String]) in ids.compactMap { id in vectors[id].map { (id: id, vector: $0) } } }
                e5Affinity = VectorSimilarity.affinity(
                    history: pick(seeds),
                    candidates: pick(candidates.map(\.id)),
                    disliked: pick(dismissals.map(\.videoId))
                )
                rank()
                Self.log.info("refine: e5-small over \(vectors.count, privacy: .public) videos in \(PerfLog.ms(since: start), privacy: .public) ms")

                // 3. Judge on the top 40 only if thermal, battery, and available RAM allow it.
                if case .skip(let reason) = LocalModels.policy(
                    isPlayingVideo: self.isPlaying?() ?? false,
                    modelsReady: models.state == .ready,
                    requiredMemoryBytes: LocalModels.judgeRequiredMemoryBytes
                ) {
                    models.lastSkipReason = reason.message
                    Self.log.info("refine: judge skipped (\(reason.message, privacy: .public))")
                    return
                }
                let top = Array(ranked.prefix(Self.judgedCount))
                let prompt = JudgePrompt.profile(
                    subscriptions: (subscriptions?.channels ?? []).map(\.name),
                    recent: profile.recent.map { h in
                        (h.title, h.channelName, h.lengthSeconds.flatMap { $0 > 0 ? h.positionSeconds / Double($0) : nil })
                    },
                    dismissed: dismissals.map(\.title)
                )
                let judge = JevJudge(directory: judgeDir)
                let logits = try await judge.logits(
                    profile: prompt,
                    candidates: top.map { ($0.id, $0.title, $0.channel ?? "", $0.duration) }
                )
                try Task.checkCancellation()
                guard profileKey == key, LocalModels.isEnabled else { return }
                judgedOrder = JudgeFusion.resort(top.map(\.id), logits: logits)
                rank()
                Self.log.info("refine: judged \(logits.count, privacy: .public) in \(PerfLog.ms(since: start), privacy: .public) ms")
            } catch is CancellationError {
                Self.log.info("refine: cancelled at \(PerfLog.ms(since: start), privacy: .public) ms")
            } catch {
                models.lastSkipReason = error.localizedDescription
                Self.log.info("refine: failed (\(error.localizedDescription, privacy: .private)) at \(PerfLog.ms(since: start), privacy: .public) ms")
            }
        }
    }

}

struct ForYouView: View {
    @Environment(AppState.self) private var app
    @Bindable var model: ForYouModel
    @Binding var path: [SubscriptionDestination]
    let onOpenSettings: () -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass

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
                        ContentUnavailableView {
                            Label("Couldn't load For You", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(error)
                        } actions: {
                            Button("Try Again") { Task { await model.load(force: true) } }
                        }
                    } else {
                        ContentUnavailableView(
                            "Nothing new",
                            systemImage: "sparkles",
                            description: Text("Pull down to refresh.")
                        )
                    }
                } else if sizeClass == .regular {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 290, maximum: 420), spacing: 18)], spacing: 22) {
                            ForEach(model.rows) { row in
                                Button { openVideo(row) } label: {
                                    VideoCardView(
                                        videoId: row.entry.id,
                                        title: row.title,
                                        channelName: row.entry.channel ?? "",
                                        channelId: row.entry.channelId,
                                        thumbnailURL: row.thumbnail,
                                        views: row.entry.views,
                                        progress: row.progress
                                    )
                                }
                                .buttonStyle(PrefetchButtonStyle { app.prefetch(row.entry.id) })
                                .contextMenu { rowContextMenu(row) }
                            }
                        }
                        .padding()
                    }
                    .refreshable { await model.load(force: true) }
                } else {
                    List(model.rows) { row in
                        Button { openVideo(row) } label: {
                            VideoRowView(
                                videoId: row.entry.id,
                                title: row.title,
                                channelName: row.entry.channel,
                                channelId: row.entry.channelId,
                                thumbnailURL: row.thumbnail,
                                durationSeconds: row.entry.duration,
                                metadata: row.entry.views.flatMap { $0 > 0 ? Formatters.views($0) : nil },
                                progress: row.progress
                            )
                        }
                        .buttonStyle(PrefetchButtonStyle { app.prefetch(row.entry.id) })
                        .swipeActions(edge: .trailing) {
                            Button("Not interested") {
                                model.session.dismiss(row.entry, hideChannel: false)
                            }
                        }
                        .contextMenu { rowContextMenu(row) }
                    }
                    .listStyle(.plain)
                    .refreshable { await model.load(force: true) }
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
                if model.session.canUndo {
                    HStack(spacing: 12) {
                        Text("Hidden")
                            .font(.subheadline)
                        Button("Undo") { model.session.undo() }
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .task { await model.load() }
            .onAppear { model.isVisible = true }
            .onDisappear { model.isVisible = false }
        }
    }

    private func openVideo(_ row: ForYouRowItem) {
        let e = row.entry
        app.player.open(.init(
            videoId: e.id,
            title: e.title,
            channelName: e.channel ?? "",
            channelId: e.channelId,
            lengthSeconds: e.duration,
            publishedAt: nil,
            displayTitle: row.title,
            thumbnailURL: row.thumbnail
        ))
    }

    @ViewBuilder
    private func rowContextMenu(_ row: ForYouRowItem) -> some View {
        let e = row.entry
        if let cid = e.channelId, ChannelID.isValid(cid) {
            Button {
                path.append(.channel(.id(cid), name: e.channel))
            } label: {
                Label("Open Channel", systemImage: "person.circle")
            }
        }
        Button {
            app.downloads.save(videoId: e.id, title: e.title, channelName: e.channel ?? "",
                               channelId: e.channelId, lengthSeconds: e.duration)
        } label: {
            Label("Download", systemImage: "arrow.down.circle")
        }
        Button {
            model.session.dismiss(row.entry, hideChannel: false)
        } label: {
            Label("Not interested", systemImage: "hand.thumbsdown")
        }
        if e.channelId != nil {
            Button {
                model.session.dismiss(row.entry, hideChannel: true)
            } label: {
                Label("Hide channel", systemImage: "nosign")
            }
        }
        if let url = YouTubeURL.watchURL(videoId: e.id) {
            ShareLink(item: url) {
                Label("Share Link", systemImage: "square.and.arrow.up")
            }
        }
    }
}

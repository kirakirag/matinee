import Foundation
import MatineeKit
import Observation
import UIKit

enum AppTab: Hashable {
    case subscriptions
    case forYou
    case history
    case downloads
    case search
}

@MainActor @Observable
final class AppState {
    let store: Store
    let worker: WorkerClient
    let dearrow: DeArrowService
    let sponsorBlock: SponsorBlockService
    let feedService: FeedService
    let related: RelatedService
    let hlsCache: HLSStreamCache
    let prefetcher: StreamPrefetcher
    let downloads: DownloadManager
    let localModels: LocalModels
    let sync: SyncController
    let subscriptions: Subscriptions
    let feed: FeedModel
    let forYou: ForYouModel
    let search: SearchModel
    let history: HistoryModel
    let player: PlayerController

    @ObservationIgnored private var memoryWarningObserver: NSObjectProtocol?

    var selectedTab: AppTab = .subscriptions
    var subscriptionsPath: [SubscriptionDestination] = []
    var forYouPath: [SubscriptionDestination] = []
    var historyPath: [SubscriptionDestination] = []
    var downloadsPath: [SubscriptionDestination] = []
    var searchPath: [SubscriptionDestination] = []
    var showSettings = false
    var errorNotice: String?

    /// Opens `Store` and warms `HLSStreamCache` off the main thread so launch stays responsive.
    static func make(backgroundEvents: BackgroundDownloadEvents) async throws -> AppState {
        let start = PerfLog.now()
        let (store, hlsCache) = try await Task.detached { () throws -> (Store, HLSStreamCache) in
            let store = try Store(path: Store.defaultURL())
            let cache = HLSStreamCache()
            cache.load()
            return (store, cache)
        }.value
        PerfLog.mark("storeReady", detail: "ms=\(PerfLog.ms(since: start))")
        return AppState(store: store, hlsCache: hlsCache, backgroundEvents: backgroundEvents)
    }

    init(store: Store, hlsCache: HLSStreamCache, backgroundEvents: BackgroundDownloadEvents) {
        let worker = EmbeddedWorker.client(parallel: 2, timeout: .seconds(60))
        // Playback's own connections, so a tap never waits behind search, For You's paced fetches or downloads; two,
        // so it never waits behind a prefetch either.
        let playbackWorker = EmbeddedWorker.client(parallel: 2, timeout: .seconds(60))
        let dearrow = DeArrowService(store: store)
        let sponsorBlock = SponsorBlockService(store: store)
        let feedService = FeedService(store: store)
        let related = RelatedService(store: store, fetch: { id in try await worker.related(of: id) })
        let downloads = DownloadManager(store: store, worker: worker, sponsorBlock: sponsorBlock,
                                        backgroundEvents: backgroundEvents)
        let localModels = LocalModels()
        let prefetcher = StreamPrefetcher(worker: playbackWorker, cache: hlsCache, hasLocalCopy: { id in
            guard let d = try? store.download(videoId: id) else { return false }
            return LocalCopy.file(for: d, in: DownloadManager.defaultDirectory) != nil
        }, onPrefetched: { elapsed in
            PerfLog.mark("prefetchDone", detail: "ms=\(elapsed)")
        })
        let subscriptions = Subscriptions(store: store)
        let feed = FeedModel(store: store, service: feedService, dearrow: dearrow) {
            PerfLog.markFirstContent(source: "feed", count: $0)
        }
        let forYou = ForYouModel(store: store, related: related, dearrow: dearrow, undoDuration: .seconds(5)) {
            PerfLog.markFirstContent(source: "forYou", count: $0)
        }
        forYou.subscriptions = subscriptions
        let search = SearchModel(store: store, worker: worker, dearrow: dearrow, suggestions: SuggestionService())
        let history = HistoryModel(store: store, dearrow: dearrow) {
            PerfLog.markFirstContent(source: "history", count: $0)
        }
        let sync = SyncController(store: store) { changes in
            Task {
                if changes.channels > 0 {
                    await subscriptions.reload()
                }
                if changes.history > 0 {
                    await history.reload()
                    await feed.reloadProgress()
                }
                if changes.history + changes.dismissals + changes.channels > 0 {
                    forYou.session.invalidate()
                    if forYou.isVisible { await forYou.load()?.value }
                }
            }
        }
        let player = PlayerController(
            worker: playbackWorker,
            history: history,
            sponsorBlock: sponsorBlock,
            hlsCache: hlsCache,
            prefetcher: prefetcher,
            downloads: downloads
        )

        self.store = store
        self.worker = worker
        self.dearrow = dearrow
        self.sponsorBlock = sponsorBlock
        self.feedService = feedService
        self.related = related
        self.hlsCache = hlsCache
        self.prefetcher = prefetcher
        self.downloads = downloads
        self.localModels = localModels
        self.sync = sync
        self.subscriptions = subscriptions
        self.feed = feed
        self.forYou = forYou
        self.search = search
        self.history = history
        self.player = player

        forYou.localModels = localModels
        forYou.rankingText.describe = { ids in try await worker.descriptions(of: ids) }
        forYou.isPlaying = { [weak player] in
            guard let player else { return false }
            return player.isPresented && player.phase != .idle
        }
        localModels.onReady = { [weak forYou] in forYou?.refine() }

        downloads.playingVideoId = { [weak player] in player?.item?.videoId }
        subscriptions.onChange = { [weak feed] in feed?.subscriptionsChanged() }
        subscriptions.onError = { [weak self] msg in self?.errorNotice = msg }
        history.onError = { [weak self] msg in self?.errorNotice = msg }
        forYou.session.onError = { [weak self] msg in self?.errorNotice = msg }
        player.onOpen = { [weak forYou] in forYou?.stopRefining() }
        player.onHistoryChanged = { [weak history, weak feed, weak forYou] in
            Task {
                await history?.reload()
                await feed?.reloadProgress()
                await forYou?.reloadProgress()
            }
        }
        player.onWatched = { [weak downloads] videoId in
            downloads?.watched(videoId)
        }
        player.onOpenChannel = { [weak self] ref, name in
            self?.openChannel(ref, name: name)
        }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak forYou] _ in
            MainActor.assumeIsolated {
                forYou?.stopRefining()
                LocalModels.clearGPUCache()
            }
        }
    }

    func warmUp() {
        sync.start()
        Task {
            let start = PerfLog.now()
            let ready = await worker.warmUp()
            PerfLog.mark(ready ? "workerWarm" : "workerUnavailable", detail: "ms=\(PerfLog.ms(since: start))")
        }
    }

    func prefetch(_ videoId: String) {
        Task { await prefetcher.prefetch(videoId) }
    }

    /// Pushes the channel page onto the tab the user is currently viewing.
    /// A link pasted into Search: a video plays, a channel or playlist opens in the Search tab.
    func openLink(_ link: PastedLink) {
        switch link {
        case .video(let id, let start):
            player.open(PlaybackItem(videoId: id, startAt: start))
        case .channel(let ref):
            searchPath.append(.channel(ref, name: nil))
        case .playlist(let id):
            searchPath.append(.playlist(id, title: nil))
        }
    }

    func openChannel(_ ref: ChannelRef, name: String?) {
        let dest = SubscriptionDestination.channel(ref, name: name)
        switch selectedTab {
        case .subscriptions: subscriptionsPath.append(dest)
        case .forYou: forYouPath.append(dest)
        case .history: historyPath.append(dest)
        case .downloads: downloadsPath.append(dest)
        case .search: searchPath.append(dest)
        }
    }

    func rebuildForSettings() {
        feed.rebuild()
        forYou.rebuild()
        search.rebuild()
        history.rebuild()
    }
}

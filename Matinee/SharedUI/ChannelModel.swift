import Foundation
import MatineeKit
import Observation

/// Videos and playlists load independently. A channel handle first needs the listing's channel ID.
@MainActor @Observable
final class ChannelModel {
    private static let playlistPageSize = 30

    private(set) var name: String?
    private(set) var channelId: String?
    private(set) var avatarURL: URL?
    private(set) var videoRows: [FeedRow] = []
    private(set) var playlists: [ListedEntry] = []
    private(set) var videosError: String?
    private(set) var playlistsError: String?
    private(set) var isLoadingVideos = false
    private(set) var isLoadingPlaylists = false
    private(set) var notFound = false

    private let store: Store
    private let worker: WorkerClient
    private let dearrow: DeArrowService
    private let fetch: FeedService.Fetch
    private let ref: ChannelRef

    private var videos: [FeedVideo] = []
    private var progress: [String: Double] = [:]
    private var branding: [String: Branding] = [:]
    private var pager = SearchPager()
    private var videosDone = false
    private var playlistsDone = false
    private var videosTask: Task<Void, Never>?
    private var playlistsTask: Task<Void, Never>?
    private var visible = false
    private var needsMorePlaylists = false

    var uploadsPlaylistId: String? {
        guard let id = channelId, ChannelID.isValid(id) else { return nil }
        return "UU" + id.dropFirst(2)
    }

    init(store: Store, worker: WorkerClient, dearrow: DeArrowService, ref: ChannelRef, name: String?, avatarURL: URL? = nil,
         fetch: @escaping FeedService.Fetch = FeedService.urlSession) {
        self.store = store
        self.worker = worker
        self.dearrow = dearrow
        self.ref = ref
        self.name = name
        self.avatarURL = avatarURL
        self.fetch = fetch
        if case .id(let id) = ref { self.channelId = id }
    }

    func load() {
        visible = true
        if channelId != nil, videosTask == nil, !videosDone { loadVideos() }
        if playlistsTask != nil { isLoadingPlaylists = true }
        else if !playlistsDone { loadPlaylists() }
        else if needsMorePlaylists { loadMorePlaylists() }
    }

    /// Keep the previous rows visible until their replacements arrive.
    func refresh() async {
        videosDone = false
        playlistsDone = false
        cancel()
        videosError = nil
        playlistsError = nil
        notFound = false
        load()
        while let playlistsTask { await playlistsTask.value }
        await videosTask?.value
    }

    func cancel() {
        visible = false
        videosTask?.cancel()
        // A subsequent page consumes the worker's iterator even when we discard its reply.
        // Retain that page for the next appearance. Refresh always starts with a new cursor.
        if !playlistsDone {
            playlistsTask?.cancel()
            pager.cancel()
            playlistsTask = nil
        }
        videosTask = nil
        isLoadingVideos = false
        isLoadingPlaylists = false
    }

    func rebuild() {
        videoRows = FeedRow.make(videos, branding: branding, progress: progress)
    }

    private func loadVideos() {
        guard let id = channelId, let url = FeedService.feedURL(channelId: id) else {
            videosError = "Couldn't load the latest videos."
            return
        }
        isLoadingVideos = true
        let store = store
        videosTask = Task {
            defer {
                if !Task.isCancelled {
                    videosTask = nil
                    isLoadingVideos = false
                }
            }
            do {
                let parsed = try RSSParser.parse(try await fetch(url), expectedChannelId: id)
                try Task.checkCancellation()
                isLoadingVideos = false
                videosError = nil
                videos = parsed
                if name?.isEmpty != false { name = parsed.first?.channelName }
                rebuild()

                let latest = await Task.detached { (try? store.progress()) ?? [:] }.value
                try Task.checkCancellation()
                progress = latest
                rebuild()
                let result = await dearrow.branding(for: parsed.map(\.videoId))
                try Task.checkCancellation()
                branding = result
                videosDone = true
                rebuild()
            } catch {
                guard !Task.isCancelled else { return }
                videosError = "Couldn't load the latest videos: \(PlaybackFailure.classify(error).message)"
            }
        }
    }

    func loadMorePlaylists() {
        guard visible, playlistsTask == nil, let cursor = pager.cursor, let token = pager.loadMore() else { return }
        loadPlaylists(cursor: cursor, token: token)
    }

    private func loadPlaylists() {
        let token = pager.start()
        loadPlaylists(cursor: nil, token: token)
    }

    private func loadPlaylists(cursor: Int?, token: Int) {
        needsMorePlaylists = false
        isLoadingPlaylists = true
        playlistsTask = Task {
            do {
                let page: ListPage
                if let cursor {
                    page = try await worker.more(cursor: cursor, n: Self.playlistPageSize)
                } else {
                    page = try await worker.list(.channelPlaylists(ref), first: Self.playlistPageSize)
                }
                guard !Task.isCancelled, let new = pager.received(page, token: token) else { return }
                playlistsTask = nil
                isLoadingPlaylists = false
                if cursor == nil {
                    if case .handle = ref {
                        guard let id = page.channelId, ChannelID.isValid(id) else { notFound = true; return }
                        if name?.isEmpty != false { name = page.channel }
                        if channelId != id {
                            videosTask?.cancel()
                            channelId = id
                            loadVideos()
                        }
                    }
                    notFound = false
                    playlistsDone = true
                    playlists = new
                } else {
                    playlists += new
                }
                playlistsError = nil
                // A page consisting entirely of repeats won't cause a new last row to appear.
                needsMorePlaylists = new.isEmpty && pager.canLoadMore
                if needsMorePlaylists { loadMorePlaylists() }
            } catch {
                guard !Task.isCancelled, pager.failed(token: token) else { return }
                playlistsTask = nil
                isLoadingPlaylists = false
                playlistsDone = false
                if channelId == nil, case .handle = ref, case .failed? = error as? WorkerError {
                    notFound = true
                    return
                }
                playlistsError = Self.message(for: error)
            }
        }
    }

    private static func message(for error: any Error) -> String {
        let failure = PlaybackFailure.classify(error)
        switch failure {
        case .network, .timedOut: return "Couldn't load playlists: \(failure.message)"
        default:
            if case .failed(let message)? = error as? WorkerError { return "Couldn't load playlists: \(message.prefix(200))" }
            return "Couldn't load playlists: \(failure.message)"
        }
    }
}

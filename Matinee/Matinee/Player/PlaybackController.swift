import AppKit
import AVFoundation
import MatineeKit
import Observation
import os

/// Window-level playback state: which video is current, the phase it is in, and its history position.
@MainActor @Observable final class PlaybackController {
    enum Phase: Equatable { case idle, resolving, waiting(seconds: Int), loading, playing, failed(PlaybackFailure) }

    struct Item: Equatable {
        let videoId: String
        /// Empty for a pasted link until the resolve fills it in, with the channel and length.
        var title: String
        var channelName: String
        var channelId: String?
        var lengthSeconds: Int?
        let publishedAt: Date?
        /// What the list showed (e.g. DeArrow's), for the player and banner only; history keeps `title`.
        var displayTitle: String? = nil
        var thumbnailURL: URL? = nil
        /// Where to start (a pasted link's `t=`), instead of the history's resume position.
        var startAt: Double? = nil
    }

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let resolver: PlaybackResolver
    @ObservationIgnored private let sponsorBlock: SponsorBlockService?
    /// The current video's segments to skip; nil until SponsorBlock answers (it never holds up playback).
    @ObservationIgnored private var skipper: SponsorSkipper?
    @ObservationIgnored private var segmentsTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// The notice is a skip's: a shake undoes it, a nod keeps it.
    @ObservationIgnored private var skipNoticeShown = false
    /// Set by the app: AirPods nods, shakes and tilts (Settings' "Head gestures"), acted on while the player is open
    /// and Matinee is in front.
    @ObservationIgnored var headGestures: HeadGestureService? {
        didSet {
            headGestures?.onOutput = { [weak self] in self?.headOutput($0) }
            syncHeadTracking()
        }
    }
    /// What the last head gesture did, while ⌘Z can still take it back.
    private struct GestureAction {
        enum Effect { case pause, seek(from: Double), next(from: Item, inQueue: Bool) }
        var effect: Effect
        /// The nod or shake and its features, to learn from; nil for a tilt.
        var learnt: (label: GestureLabel, features: [Double])?
        var tiltLeft = false
        /// How many seeks a tilt's hold has made.
        var seeks = 1
        var at = ContinuousClock.now
    }
    @ObservationIgnored private var lastGesture: GestureAction?
    @ObservationIgnored private var gestureSettle: Task<Void, Never>?
    /// A movement that was nearly a gesture: the key for the same action right after it teaches it.
    @ObservationIgnored private var nearMiss: (label: GestureLabel, features: [Double], at: ContinuousClock.Instant)?
    /// A tilt that fell short: the arrow key the same way right after it teaches a shallower tilt.
    @ObservationIgnored private var tiltNearMiss: (left: Bool, at: ContinuousClock.Instant)?
    /// ⌘Z takes a gesture back this long; left standing that long, it is learnt as meant.
    private static let gestureUndoWindow = Duration.seconds(8)
    /// The opposite key this soon after a gesture means the gesture wasn't meant.
    private static let gestureReversalWindow = Duration.seconds(2)
    private static let nearMissWindow = Duration.milliseconds(2500)
    /// Tilt seeks this close together are one hold, taken back together.
    private static let tiltRunGap = Duration.milliseconds(1500)
    @ObservationIgnored private let player: MPVPlayer
    @ObservationIgnored private var session = PlaybackSession()
    @ObservationIgnored private var openTask: Task<Void, Never>?
    /// How long a closed player keeps its video loaded. mpv's cache can hold over a GiB, so it goes after this.
    private static let unloadDelay = Duration.seconds(5 * 60)
    @ObservationIgnored private var unloadTask: Task<Void, Never>?
    /// The closed player's video was unloaded; `resume` loads it again where it was.
    @ObservationIgnored private var unloaded = false
    /// False from `open` until the stream is handed to mpv.
    @ObservationIgnored private var loaded = false
    /// True once mpv has loaded the current open's file; time reports before that belong to the previous file.
    @ObservationIgnored private var fileLoaded = false
    /// True once mpv has reported a position for the current open: only then is there a history entry to write.
    @ObservationIgnored private var started = false
    @ObservationIgnored private var lastSave = Date.distantPast
    @ObservationIgnored private var openedAt = ContinuousClock.now
    @ObservationIgnored private var resolveMs = 0
    @ObservationIgnored private var cached = false
    /// The current video already got a fresh resolve after a 403; a second 403 is shown.
    @ObservationIgnored private var retriedRefused = false
    @ObservationIgnored private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Matinee", category: "playback")

    private(set) var item: Item?
    @ObservationIgnored private var queue: PlayQueue<Item>?
    /// Bumped by every `open`, so a page that started an earlier queue can't extend the current one.
    @ObservationIgnored private var queueToken = 0
    /// Position in the queue and its length, nil without one.
    private(set) var queueInfo: (position: Int, count: Int)?
    /// The playlist the queue came from, shown beside "n of N".
    private(set) var queueTitle: String?
    /// Set by the Navigator: opens the current video's channel page.
    /// AirPods, media keys and Control Center.
    @ObservationIgnored private var nowPlaying: NowPlaying?
    @ObservationIgnored var onOpenChannel: ((ChannelRef, String) -> Void)?
    /// Set by the app: saves the current video for offline viewing (`s` in the player).
    @ObservationIgnored var onSaveOffline: ((Item) -> Void)?
    /// Called when the user leaves a video watched to the end, so its download can go.
    @ObservationIgnored var onWatched: ((String) -> Void)?
    /// Set by the app: subscribes to the current video's channel, or unsubscribes (`d` in the player).
    @ObservationIgnored var onToggleSubscription: ((Item) -> Void)?
    /// Set by the app: the first page of a video's comments, and the page after a cursor (read-only), from the list worker.
    @ObservationIgnored var loadComments: ((String) async throws -> CommentPage)?
    @ObservationIgnored var loadMoreComments: ((Int) async throws -> CommentPage)?
    /// Set by the app: a comment's next replies, from the cursor of the comments' first page.
    @ObservationIgnored var loadReplies: ((Int, String) async throws -> ReplyPage)?
    /// The first page's cursor, which stays valid for replies after the last page.
    @ObservationIgnored private var repliesCursor: Int?
    @ObservationIgnored private var commentsTask: Task<Void, Never>?
    /// Where the next page of comments starts; nil once they're all loaded.
    @ObservationIgnored private var commentsCursor: Int?
    /// The video the comments below belong to.
    @ObservationIgnored private var commentsVideoId: String?
    /// Set by the app: a video opened alone, with its queue token, so its channel playlist can become the queue.
    @ObservationIgnored var onSingleOpen: ((Item, Int) -> Void)?
    private(set) var phase = Phase.idle
    private(set) var isPresented = false
    /// Shrunk to a corner of the window, still playing while you browse.
    private(set) var isMini = false
    private(set) var braveError: String?
    /// Shown briefly over the controls: "Skipped Sponsor · U to undo", or why subtitles failed.
    private(set) var notice: String?
    enum CommentsStatus: Equatable { case idle, loading, loaded, failed(String) }
    /// The side panel (O) is open: Up next and/or comments, whichever are switched on. Both also load once a
    /// video's first frame is shown.
    private(set) var panelVisible = false
    enum PanelTab: Equatable { case upNext, comments }
    /// Up next when it's on; switching to comments loads them if they aren't yet.
    var panelTab = PanelTab.upNext {
        didSet { if panelTab == .comments, panelVisible { loadCommentsIfNeeded() } }
    }
    /// The selected row in each list, moved with ↑/↓ while the panel is open.
    private(set) var upNextSelection = 0
    private(set) var commentSelection = 0
    /// The panel is shown and takes ↑/↓/Return/Tab/Escape.
    var panelOpen: Bool { panelVisible && (Self.commentsEnabled || Self.upNextEnabled) }
    /// The videos the watch page suggests next (Settings' Recommendations).
    private(set) var upNext: [ListedEntry] = []
    private(set) var upNextStatus = CommentsStatus.idle
    /// Set by the app: the watch page's suggestions, from RelatedService's cache.
    @ObservationIgnored var loadRelated: ((String) async throws -> [ListedEntry])?
    @ObservationIgnored private var upNextTask: Task<Void, Never>?
    @ObservationIgnored private var upNextVideoId: String?
    /// Settings' "Up next and For You".
    static var upNextEnabled: Bool { ForYouModel.isEnabled }
    private(set) var comments: [VideoComment] = []
    private(set) var commentCount: Int?
    private(set) var commentsStatus = CommentsStatus.idle
    /// The next page of comments: loading, or why it failed.
    private(set) var moreComments = CommentsStatus.idle
    /// A comment's replies, fetched ten at a time once its "N replies" is clicked.
    struct ReplyThread: Equatable {
        var replies: [VideoComment] = []
        var status = CommentsStatus.idle
        var done = false
        var expanded = false
    }
    /// By comment id.
    private(set) var replyThreads: [String: ReplyThread] = [:]
    /// Settings' "Show comments".
    static var commentsEnabled: Bool { UserDefaults.standard.bool(forKey: "showComments") }
    private(set) var position = 0.0
    private(set) var duration: Double?
    private(set) var isPaused = false
    /// Playback is stalled waiting for data.
    private(set) var isBuffering = false
    @ObservationIgnored private var stalledAt: ContinuousClock.Instant?
    private(set) var volume = 100.0
    /// Heights the current video is available in, highest first; empty until it is resolved.
    private(set) var qualities: [Int] = []
    /// Height of the stream playing now.
    private(set) var currentHeight: Int?
    /// The chosen cap for the current video; nil is "Best". Each new video starts at Settings' default.
    private(set) var maxHeight: Int?
    /// The current video has a finished download, so the quality list offers it.
    private(set) var hasSavedCopy = false
    /// The download is what's playing (not a stream).
    private(set) var playingSaved = false
    /// The download's video height, once read from the file.
    private(set) var savedHeight: Int?
    /// The user picked a stream quality for a downloaded video; reloads stream instead of playing the file.
    @ObservationIgnored private var streamSaved = false
    /// The lists opened with `q`, `v` and `a`, driven by ↑/↓/Return/Escape.
    enum Menu: Equatable { case quality, subtitles, audio }
    private(set) var menu = Menu.quality
    /// Selected row of the open `menu`, nil while it is closed.
    private(set) var menuIndex: Int?
    /// The current video's caption tracks (uploaded, then the auto-generated one in its spoken language).
    private(set) var subtitleTracks: [SubtitleTrack] = []
    /// The track shown, nil for none; set while its file is still being fetched.
    private(set) var subtitle: SubtitleTrack?
    private(set) var subtitleLoading = false
    @ObservationIgnored private var subtitleFile: URL?
    @ObservationIgnored private var subtitleTask: Task<Void, Never>?
    @ObservationIgnored private let subtitleStore: SubtitleStore
    /// The tracks saved with the current video's download: listed before (and without) a resolve.
    @ObservationIgnored private var savedSubtitles: [SubtitleTrack] = []
    /// The current video's audio languages when it has several (dubs); empty for a saved download.
    private(set) var audioTracks: [AudioTrack] = []
    private(set) var audioTrack: AudioTrack?
    /// The remembered subtitle language was applied to the current video (a reload keeps what's shown).
    @ObservationIgnored private var tracksChosen = false
    /// Remembered across videos: the last subtitle language picked ("" is off) and audio language ("" is the original).
    private static var subtitleLanguage: String {
        get { UserDefaults.standard.string(forKey: "subtitleLanguage") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "subtitleLanguage") }
    }
    private static var audioLanguage: String {
        get { UserDefaults.standard.string(forKey: "audioLanguage") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "audioLanguage") }
    }
    private(set) var speed = 1.0
    /// The window is in macOS fullscreen, as its notifications report (so the green button and ⌃⌘F count too).
    private(set) var isFullscreen = false
    @ObservationIgnored private weak var fullscreenWindow: NSWindow?
    /// Bumped on every player command, so the view can show its controls.
    private(set) var commandCount = 0
    /// mpv's render view. It lives as long as the player, so it stays in the window rather than being re-created.
    var videoView: NSView { player.view }

    init(store: Store, resolver: PlaybackResolver, player: MPVPlayer, sponsorBlock: SponsorBlockService? = nil,
         subtitleStore: SubtitleStore = SubtitleStore(directory: URL.cachesDirectory.appending(path: "Subtitles"),
                                                      saved: DownloadFiles.directory)) {
        self.store = store
        self.resolver = resolver
        self.sponsorBlock = sponsorBlock
        self.player = player
        self.subtitleStore = subtitleStore
        player.onTime = { [weak self] position, duration in self?.timeChanged(position, duration) }
        player.onPause = { [weak self] in self?.isPaused = $0 }
        player.onVolume = { [weak self] in self?.volume = $0 }
        player.onSpeed = { [weak self] in self?.speed = $0 }
        player.onBuffering = { [weak self] in self?.buffering($0) }
        player.onFileLoaded = { [weak self] in self?.loadedFile() }
        player.onFirstFrame = { [weak self] in self?.firstFrame() }
        player.onEndOfFile = { [weak self] in self?.endOfFile() }
        player.onLoadError = { [weak self] in self?.loadFailed($0) }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.saveHistory()
                self?.reportIfWatched()
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: nil, queue: .main) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                self?.fullscreenWindow = window
                self?.isFullscreen = true
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isFullscreen = false }
        }
        nowPlaying = NowPlaying(player: self)
    }

    /// Opens one video and clears any queue.
    func open(_ item: Item) {
        isMini = false
        queueToken += 1
        queue = nil
        queueInfo = nil
        queueTitle = nil
        start(item)
        onSingleOpen?(item, queueToken)
    }

    /// Opens `items[start]` and queues the rest, so next/previous and end of file move through them.
    /// Returns a token for `appendToQueue`, valid until the next `open`.
    @discardableResult func open(_ items: [Item], start: Int, title: String? = nil) -> Int {
        queueToken += 1
        let queue = PlayQueue(items, start: start)
        guard let first = queue.current else { return queueToken }
        isMini = false
        self.queue = queue
        queueTitle = title
        publishQueue()
        self.start(first)
        return queueToken
    }

    /// Adds items to the end of the queue `token` came from; ignored once another video or queue was opened.
    func appendToQueue(_ items: [Item], token: Int) {
        guard token == queueToken, var q = queue, !items.isEmpty else { return }
        q.append(contentsOf: items)
        queue = q
        publishQueue()
    }

    /// Makes `items` the queue around the video playing now, without restarting it. Only while nothing else was
    /// opened since the single open `token` came from, and the video is still `items[index]`.
    /// Returns a token for `appendToQueue`, or nil when it no longer applies.
    func adoptQueue(_ items: [Item], at index: Int, title: String, token: Int) -> Int? {
        guard token == queueToken, queue == nil, items.indices.contains(index),
              item?.videoId == items[index].videoId else { return nil }
        queueToken += 1
        queue = PlayQueue(items, start: index)
        queueTitle = title
        publishQueue()
        return queueToken
    }

    /// True while the queue `token` came from is still the player's, so its source should keep loading.
    func isCurrentQueue(_ token: Int) -> Bool { token == queueToken && queue != nil }

    private func publishQueue() {
        queueInfo = queue.map { (position: $0.position, count: $0.count) }
    }

    private func advance(_ move: (inout PlayQueue<Item>) -> Item?) {
        guard var q = queue, let next = move(&q) else { return }
        queue = q
        publishQueue()
        start(next)
    }

    private func start(_ item: Item) {
        saveHistory()
        reportIfWatched()
        openTask?.cancel()
        unloadTask?.cancel()
        unloaded = false
        let token = session.begin()
        self.item = item
        retriedRefused = false
        maxHeight = Self.defaultMaxHeight
        qualities = []
        currentHeight = nil
        menuIndex = nil
        subtitleTask?.cancel()
        subtitleTracks = []
        subtitle = nil
        subtitleLoading = false
        subtitleFile = nil
        savedSubtitles = []
        audioTracks = []
        audioTrack = nil
        tracksChosen = false
        hasSavedCopy = false
        playingSaved = false
        savedHeight = nil
        streamSaved = false
        isPresented = !isMini   // the queue advancing keeps a mini player mini
        phase = .resolving
        braveError = nil
        position = 0
        duration = item.lengthSeconds.map(Double.init)
        isPaused = false
        isBuffering = false
        stalledAt = nil
        loaded = false
        fileLoaded = false
        started = false
        lastSave = .distantPast
        openedAt = .now
        player.stop()
        player.play()   // mpv keeps the pause state across loadfile, so a dismiss or Space during resolving survives
        openTask = Task { await run(item, token) }
        if panelVisible { loadPanel() }
        syncHeadTracking()
    }

    /// Leaving the player (Escape, another section, a channel) keeps the video playing in the corner. A video that
    /// failed has nothing to keep playing, so it closes.
    func minimize() {
        guard isPresented else { return }
        if case .failed = phase { return dismiss() }
        leaveFullscreen()
        menuIndex = nil
        isPresented = false
        isMini = true
        syncHeadTracking()
    }

    /// Stops: pauses, saves the position, and frees the video a while later (the mini player's ✕, closing the window).
    func dismiss() {
        leaveFullscreen()
        menuIndex = nil
        saveHistory()
        reportIfWatched()
        player.pause()
        isPresented = false
        isMini = false
        lastGesture = nil
        gestureSettle?.cancel()
        nearMiss = nil
        syncHeadTracking()
        unloadTask?.cancel()
        unloadTask = Task { [weak self] in
            try? await Task.sleep(for: Self.unloadDelay)
            guard !Task.isCancelled else { return }
            self?.unload()
        }
    }

    /// Frees the closed player's video and mpv's cache, keeping the item and position for `resume`.
    private func unload() {
        guard item != nil, !isPresented, !isMini, !unloaded else { return }
        saveHistory()
        openTask?.cancel()
        _ = session.begin()
        fileLoaded = false   // `position` stays where it was; `started` keeps it the place `reload` resumes at
        player.stop()
        unloaded = true
    }

    func resume() {
        guard item != nil else { return }
        unloadTask?.cancel()
        isMini = false
        isPresented = true
        if unloaded {
            unloaded = false
            reload()
        }
        player.play()
        syncHeadTracking()
    }

    /// A command from the keyboard, a button or the media keys.
    func handle(_ c: PlayerCommand) {
        learnFromManual(c)
        act(c)
    }

    private func act(_ c: PlayerCommand) {
        commandCount += 1
        switch c {
        case .close: minimize()
        case .stop: dismiss()
        case .fullscreen: NSApp.keyWindow?.toggleFullScreen(nil)
        case .next:
            if queue == nil { playUpNext() } else { advance { $0.next() } }
        case .previous: advance { $0.previous() }
        case .openChannel:
            if let item, let id = item.channelId, ChannelID.isValid(id) { onOpenChannel?(.id(id), item.channelName) }
        case .quality:
            if !qualityChoices.isEmpty { open(.quality, at: qualityChoices.firstIndex(of: selectedQuality) ?? 0) }
        case .subtitles:
            if !subtitleTracks.isEmpty { open(.subtitles, at: subtitle.flatMap { subtitleTracks.firstIndex(of: $0) }.map { $0 + 1 } ?? 0) }
        case .audio:
            if audioTracks.count > 1 { open(.audio, at: audioTrack.flatMap { audioTracks.firstIndex(of: $0) } ?? 0) }
        case .toggleComments:
            let comments = Self.commentsEnabled && loadComments != nil, upNext = Self.upNextEnabled && loadRelated != nil
            guard comments || upNext else { return }
            if !upNext { panelTab = .comments } else if !comments { panelTab = .upNext }
            panelVisible.toggle()
            if panelVisible { loadPanel() }
        case .saveOffline:
            if let item { onSaveOffline?(item) }
        case .toggleSubscription:
            if let item { onToggleSubscription?(item) }
        case .undoSkip:
            if let start = skipper?.undo() {
                seek(to: start)
                noticeTask?.cancel()
                notice = nil
                skipNoticeShown = false
            }
        case .undoGesture: undoGesture()
        default: player.perform(c)
        }
    }

    /// Only toggles a window that is in fullscreen now.
    private func leaveFullscreen() {
        guard isFullscreen, let window = fullscreenWindow, window.styleMask.contains(.fullScreen) else { return }
        window.toggleFullScreen(nil)
    }

    var qualityChoices: [QualityChoice] { QualityChoice.list(saved: hasSavedCopy, heights: qualities) }

    /// What's playing: the download, or the stream at the chosen cap.
    var selectedQuality: QualityChoice { playingSaved ? .saved : maxHeight.map(QualityChoice.height) ?? .best }

    private func open(_ menu: Menu, at index: Int) {
        self.menu = menu
        menuIndex = index
    }

    /// Rows of the open menu: subtitles list "Off" first.
    private var menuCount: Int {
        switch menu {
        case .quality: qualityChoices.count
        case .subtitles: subtitleTracks.count + 1
        case .audio: audioTracks.count
        }
    }

    func menuKey(_ key: QualityMenuKey) {
        commandCount += 1
        guard let i = menuIndex else { return }
        switch key {
        case .up: menuIndex = max(i - 1, 0)
        case .down: menuIndex = min(i + 1, menuCount - 1)
        case .close: menuIndex = nil
        case .apply:
            menuIndex = nil
            guard i < menuCount else { return }   // the lists can change under an open menu
            switch menu {
            case .quality: setQuality(qualityChoices[i])
            case .subtitles: setSubtitle(i == 0 ? nil : subtitleTracks[i - 1])
            case .audio: setAudio(audioTracks[i])
            }
        }
    }

    /// Shows a caption track (nil: none) and remembers its language for the next videos.
    func setSubtitle(_ track: SubtitleTrack?) {
        Self.subtitleLanguage = track?.lang ?? ""
        tracksChosen = true
        show(track)
    }

    /// Plays another audio language from where it is, and remembers it (the original is remembered as no preference,
    /// so a video in another language plays its own).
    func setAudio(_ track: AudioTrack) {
        guard track != audioTrack, audioTracks.contains(track) else { return }
        Self.audioLanguage = track.original ? "" : track.lang
        audioTrack = track
        reload()
    }

    /// Takes a resolve's tracks: the audio language picked stays (by language, as a reload at another quality has
    /// other URLs), and the remembered subtitle language is shown once per video.
    private func adoptTracks(from r: Resolved) {
        audioTracks = playingSaved ? [] : r.audioTracks
        let lang = audioTrack?.lang
        audioTrack = audioTracks.first { $0.lang == lang } ?? TrackChoice.audio(audioTracks, preferred: Self.audioLanguage)
        adoptSubtitles(TrackChoice.merged(r.subtitles, saved: savedSubtitles))
    }

    /// Lists caption tracks; the one shown stays (by language), and the remembered language is shown once per video.
    private func adoptSubtitles(_ tracks: [SubtitleTrack]) {
        subtitleTracks = tracks
        if let shown = subtitle, let same = subtitleTracks.first(where: { $0.lang == shown.lang && $0.auto == shown.auto }) {
            subtitle = same
        }
        guard !tracksChosen, let track = TrackChoice.subtitles(subtitleTracks, preferred: Self.subtitleLanguage) else { return }
        tracksChosen = true
        show(track)
    }

    /// Fetches the track's file (or takes it from disk) and hands it to mpv once the video's file is loaded.
    private func show(_ track: SubtitleTrack?) {
        guard let videoId = item?.videoId else { return }
        subtitleTask?.cancel()
        subtitle = track
        subtitleFile = nil
        subtitleLoading = track != nil
        guard let track else {
            player.hideSubtitles()
            return
        }
        let store = subtitleStore
        subtitleTask = Task {
            do {
                let file = try await store.file(videoId: videoId, track: track)
                guard !Task.isCancelled, item?.videoId == videoId, subtitle == track else { return }
                subtitleFile = file
                subtitleLoading = false
                if fileLoaded { player.showSubtitles(file) }
            } catch {
                guard !Task.isCancelled, item?.videoId == videoId, subtitle == track else { return }
                subtitle = nil
                subtitleLoading = false
                showNotice(error.localizedDescription)
            }
        }
    }

    /// mpv has opened the current load's file: a load from before the current open is ignored, and subtitles added
    /// to the previous file are gone with it.
    private func loadedFile() {
        guard phase == .loading else { return }
        fileLoaded = true
        if let subtitleFile { player.showSubtitles(subtitleFile) }
    }

    /// Switches to the download, or re-resolves the stream at the chosen cap, and reloads where it is, keeping the
    /// pause state. The queue stays as it is.
    func setQuality(_ choice: QualityChoice) {
        guard item != nil, choice != selectedQuality else { return }
        switch choice {
        case .saved: streamSaved = false
        case .best: streamSaved = true; maxHeight = nil
        case .height(let h): streamSaved = true; maxHeight = h
        }
        reload()
    }

    /// Resolves the current video again (at `maxHeight`) and reloads it where it was, keeping the pause state.
    private func reload() {
        guard let item else { return }
        saveHistory()
        let at = started ? position : nil
        openTask?.cancel()
        let token = session.begin()
        phase = .resolving
        isBuffering = false
        stalledAt = nil
        loaded = false
        fileLoaded = false
        started = false
        openedAt = .now
        player.stop()
        openTask = Task { await run(item, token, start: at) }
    }

    func seek(to seconds: Double) {
        position = seconds
        player.seek(to: seconds)
    }
    func currentFrame() async -> CGImage? { await player.currentFrame() }
    func setVolume(_ v: Double) { player.set(volume: v) }
    func setSpeed(_ s: Double) { player.set(speed: s) }

    /// Starts resolving a video the user may open next.
    func prefetch(_ videoId: String) {
        let resolver = resolver
        let maxHeight = Self.defaultMaxHeight
        Task { await resolver.prefetch(videoId, maxHeight: maxHeight) }
    }

    /// Opens the current video in Brave (the needs-account action); shared by the button and Return.
    func openInBrave() {
        guard let videoId = item?.videoId else { return }
        braveError = nil
        let profile = UserDefaults.standard.string(forKey: "braveProfile") ?? ""
        Task {
            do { try await BraveLauncher.open(videoId: videoId, profile: profile) }
            catch { braveError = error.localizedDescription }
        }
    }

    func saveHistory() {
        guard let item, started else { return }
        lastSave = .now
        let entry = HistoryEntry(videoId: item.videoId, title: item.title, channelId: item.channelId, channelName: item.channelName,
                                 lengthSeconds: item.lengthSeconds ?? duration.map { Int($0) }, publishedAt: item.publishedAt, watchedAt: .now, positionSeconds: position)
        do { try store.recordPlayback(entry) } catch { logger.error("history save failed: \(error.localizedDescription, privacy: .private)") }
    }

    /// Leaving the current video (another one, closing, quitting, its end): tells `onWatched` if it was watched to the end.
    private func reportIfWatched() {
        guard let item, started,
              DownloadCache.isFinished(position: position, length: item.lengthSeconds ?? duration.map { Int($0) }) else { return }
        onWatched?(item.videoId)
    }

    // MARK: Opening

    /// Settings' "Default quality": 0 is Best.
    private static var defaultMaxHeight: Int? {
        let h = UserDefaults.standard.integer(forKey: "defaultQuality")
        return h > 0 ? h : nil
    }

    /// `start` overrides the item's `startAt` and the history's resume position (a quality change reloads where it was).
    private func run(_ item: Item, _ token: Int, start: Double? = nil) async {
        guard session.isCurrent(token), !Task.isCancelled else { return }
        let file = localFile(for: item)
        if start == nil { loadSegments(for: item.videoId, preferCached: file != nil) }
        hasSavedCopy = file != nil
        if file != nil, savedSubtitles.isEmpty {
            savedSubtitles = SubtitleStore.saved(videoId: item.videoId, in: DownloadFiles.directory)
            adoptSubtitles(savedSubtitles)
        }
        if let file, !streamSaved {
            // A saved download plays without resolving, so it works offline; SponsorBlock falls back to stored segments.
            let at = start ?? item.startAt ?? resumePosition(for: item)
            position = at
            playingSaved = true
            currentHeight = savedHeight
            phase = .loading
            loaded = true
            player.loadFile(file, start: at)
            if savedHeight == nil { readSavedHeight(file, token) }
            if qualities.isEmpty { lookUpStreamQualities(item.videoId, token) }
            return
        }
        playingSaved = false
        do {
            let resolveStart = ContinuousClock.now
            let resolved = try await resolver.resolve(item.videoId, maxHeight: maxHeight)
            guard session.isCurrent(token) else { return }
            fillMetadata(from: resolved)
            let elapsed = ContinuousClock.now - resolveStart
            resolveMs = Int(elapsed / .milliseconds(1))
            cached = elapsed < .milliseconds(20)   // the resolver does not say whether it hit its cache
            while let n = StartDelay.seconds(until: resolved.availableAt, now: .now) {
                phase = .waiting(seconds: n)
                let remaining = resolved.availableAt?.timeIntervalSinceNow ?? 0
                try await Task.sleep(for: .seconds(min(1, remaining + 0.3)))
                guard session.isCurrent(token) else { return }
            }
            adoptTracks(from: resolved)
            let streams = resolved.playing(audioTrack)
            guard MPVLoadPlan.isAcceptable(streams) else {
                phase = .failed(.other("Unexpected stream address."))
                return
            }
            let start = start ?? item.startAt ?? resumePosition(for: item)
            position = start
            qualities = resolved.qualities
            currentHeight = resolved.height > 0 ? resolved.height : nil
            phase = .loading
            loaded = true
            player.load(streams, start: start) { [resolver, maxHeight, lang = audioTrack?.lang] in
                await resolver.invalidate(item.videoId)
                guard let fresh = try? await resolver.resolve(item.videoId, maxHeight: maxHeight) else { return nil }
                try? await Task.sleep(for: .seconds(max(0, fresh.availableAt?.timeIntervalSinceNow ?? 0)))
                return fresh.playing(fresh.audioTracks.first { $0.lang == lang })
            }
        } catch is CancellationError {
        } catch {
            guard session.isCurrent(token) else { return }
            phase = .failed(PlaybackFailure.classify(error))
        }
    }

    /// Fills `savedHeight` (and the menu's label) from the file's video track.
    private func readSavedHeight(_ file: URL, _ token: Int) {
        Task {
            guard let track = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video).first,
                  let size = try? await track.load(.naturalSize), session.isCurrent(token) else { return }
            savedHeight = Int(size.height.rounded())
            if playingSaved { currentHeight = savedHeight }
        }
    }

    /// Resolves a downloaded video in the background so its quality list can offer the streams too, and its
    /// tracks the download didn't save can be shown. Offline, the list keeps just the file and Best, and the subtitles
    /// are the saved ones.
    private func lookUpStreamQualities(_ videoId: String, _ token: Int) {
        let resolver = resolver, cap = maxHeight
        Task {
            guard !BackgroundPause.shared.isActive,
                  let r = try? await resolver.resolve(videoId, maxHeight: cap), session.isCurrent(token) else { return }
            qualities = r.qualities
            adoptTracks(from: r)
        }
    }

    /// The finished download's file, unless it was removed meanwhile (then the video streams). Fills a pasted
    /// link's metadata from the download row.
    private func localFile(for item: Item) -> URL? {
        guard let d = try? store.download(videoId: item.videoId),
              let file = LocalCopy.file(for: d) else { return nil }
        if var current = self.item, current.videoId == d.videoId, current.title.isEmpty {
            current.title = d.title
            current.channelName = d.channelName
            current.channelId = d.channelId
            current.lengthSeconds = d.lengthSeconds
            self.item = current
            if duration == nil { duration = d.lengthSeconds.map(Double.init) }
        }
        return file
    }

    /// A pasted link opens with no metadata; the resolve supplies it, so the player, banner and history show real values.
    private func fillMetadata(from r: Resolved) {
        guard var current = item, current.title.isEmpty else { return }
        current.title = r.title ?? ""
        current.channelName = r.channel ?? ""
        current.channelId = r.channelId
        current.lengthSeconds = r.duration.map { Int($0) }
        item = current
        if duration == nil { duration = r.duration }
    }

    /// Resumes past 10 s, unless the video was nearly over.
    private func resumePosition(for item: Item) -> Double {
        guard let entry = try? store.historyEntry(videoId: item.videoId), entry.positionSeconds > 10 else { return 0 }
        if let length = item.lengthSeconds ?? entry.lengthSeconds, entry.positionSeconds >= Double(length) - 15 { return 0 }
        return entry.positionSeconds
    }

    // MARK: Player events

    private func timeChanged(_ newPosition: Double, _ newDuration: Double?) {
        guard fileLoaded else { return }
        let first = !started
        started = true
        position = newPosition
        if let newDuration { duration = newDuration }
        if let segment = skipper?.check(position: newPosition) { skip(segment) }
        if first || Date.now.timeIntervalSince(lastSave) >= 10 { saveHistory() }
    }

    // MARK: Comments

    /// Loads the current video's comments unless they're loaded or loading; a newer video cancels an older load.
    private func loadCommentsIfNeeded() {
        guard let id = item?.videoId, let loadComments else { return }
        if commentsVideoId == id, commentsStatus != .idle, !isFailed(commentsStatus) { return }
        commentsTask?.cancel()
        commentsVideoId = id
        comments = []
        commentCount = nil
        commentsCursor = nil
        commentSelection = 0
        repliesCursor = nil
        replyThreads = [:]
        moreComments = .idle
        commentsStatus = .loading
        commentsTask = Task {
            do {
                let page = try await loadComments(id)
                guard !Task.isCancelled, commentsVideoId == id else { return }
                comments = page.comments
                commentCount = page.count
                commentsCursor = page.done ? nil : page.cursor
                repliesCursor = page.cursor
                commentsStatus = .loaded
            } catch is CancellationError {
            } catch {
                guard commentsVideoId == id else { return }
                commentsStatus = .failed(PlaybackFailure.classify(error).message)
            }
        }
    }

    /// The next page, when the panel has scrolled to the last comment (or after a failed page, on "Try again").
    func loadNextComments() {
        guard commentsStatus == .loaded, moreComments != .loading, let cursor = commentsCursor, let loadMoreComments,
              let id = commentsVideoId else { return }
        moreComments = .loading
        commentsTask = Task {
            do {
                let page = try await loadMoreComments(cursor)
                guard !Task.isCancelled, commentsVideoId == id else { return }
                let seen = Set(comments.map(\.id))   // ForEach needs unique ids
                comments += page.comments.filter { !seen.contains($0.id) }
                commentsCursor = page.done ? nil : commentsCursor
                moreComments = .idle
            } catch is CancellationError {
            } catch {
                guard commentsVideoId == id else { return }
                moreComments = .failed(PlaybackFailure.classify(error).message)
            }
        }
    }

    private func loadPanel() {
        if panelTab == .comments, Self.commentsEnabled { loadCommentsIfNeeded() }
        if panelTab == .upNext, Self.upNextEnabled { loadUpNextIfNeeded() }
    }

    // MARK: Up next

    /// The current video's suggestions unless loaded or loading; a newer video cancels an older load.
    private func loadUpNextIfNeeded() {
        guard let id = item?.videoId, let loadRelated else { return }
        if upNextVideoId == id, upNextStatus != .idle, !isFailed(upNextStatus) { return }
        upNextTask?.cancel()
        upNextVideoId = id
        upNext = []
        upNextSelection = 0
        upNextStatus = .loading
        upNextTask = Task {
            do {
                let videos = try await loadRelated(id)
                guard !Task.isCancelled, upNextVideoId == id else { return }
                upNext = videos.filter { $0.id != id }
                upNextStatus = .loaded
            } catch is CancellationError {
            } catch {
                guard upNextVideoId == id else { return }
                upNextStatus = .failed(PlaybackFailure.classify(error).message)
            }
        }
    }

    /// The panel's keys: the tab shown is the one acted on.
    func panelKey(_ key: PanelKey) {
        let both = Self.upNextEnabled && Self.commentsEnabled
        let tab = Self.upNextEnabled ? (both ? panelTab : .upNext) : .comments
        switch key {
        case .close:
            panelVisible = false
        case .switchTab:
            if both { panelTab = panelTab == .upNext ? .comments : .upNext }
        case .up, .down:
            let step = key == .up ? -1 : 1
            if tab == .upNext {
                upNextSelection = max(0, min(upNext.count - 1, upNextSelection + step))
            } else {
                commentSelection = max(0, min(comments.count - 1, commentSelection + step))
                if commentSelection >= comments.count - 10 { loadNextComments() }
            }
        case .activate:
            if tab == .upNext {
                if isFailed(upNextStatus) { loadUpNextIfNeeded() }
                else if upNext.indices.contains(upNextSelection) { playUpNext(upNext[upNextSelection]) }
            } else if isFailed(commentsStatus) {
                loadCommentsIfNeeded()
            } else if comments.indices.contains(commentSelection), comments[commentSelection].hasReplies {
                // Open the replies, then each Return loads ten more, and once they're all shown it hides them.
                let id = comments[commentSelection].id
                let thread = replyThreads[id]
                if let thread, thread.expanded, isFailed(thread.status) || !thread.done {
                    loadMoreReplies(of: id)
                } else {
                    toggleReplies(of: id)
                }
            }
        }
    }

    /// Plays a suggestion on its own (it gets its own Up next); without one given, the first.
    func playUpNext(_ entry: ListedEntry? = nil) {
        guard Self.upNextEnabled, let e = entry ?? upNext.first else { return }
        open(Item(videoId: e.id, title: e.title, channelName: e.channel ?? "", channelId: e.channelId,
                  lengthSeconds: e.duration, publishedAt: nil))
    }

    /// Shows or hides a comment's replies; the first time, fetches the first ten.
    func toggleReplies(of id: String) {
        var thread = replyThreads[id] ?? ReplyThread()
        thread.expanded.toggle()
        replyThreads[id] = thread
        if thread.expanded, thread.replies.isEmpty { loadMoreReplies(of: id) }
    }

    /// The next ten replies ("Show more replies", or "Try again" after a failure).
    func loadMoreReplies(of id: String) {
        guard let cursor = repliesCursor, let loadReplies, let videoId = commentsVideoId else { return }
        var thread = replyThreads[id] ?? ReplyThread()
        guard thread.status != .loading, !thread.done else { return }
        thread.status = .loading
        replyThreads[id] = thread
        Task {
            do {
                let page = try await loadReplies(cursor, id)
                guard commentsVideoId == videoId, var thread = replyThreads[id] else { return }
                let seen = Set(thread.replies.map(\.id))
                thread.replies += page.replies.filter { !seen.contains($0.id) }
                thread.done = page.done
                thread.status = .idle
                replyThreads[id] = thread
            } catch {
                guard commentsVideoId == videoId, var thread = replyThreads[id] else { return }
                thread.status = .failed(PlaybackFailure.classify(error).message)
                replyThreads[id] = thread
            }
        }
    }

    private func isFailed(_ s: CommentsStatus) -> Bool { if case .failed = s { true } else { false } }

    // MARK: SponsorBlock

    /// Fetches segments alongside the resolve; a quality change keeps the video, so it keeps them too.
    private func loadSegments(for videoId: String, preferCached: Bool) {
        segmentsTask?.cancel()
        skipper = nil
        noticeTask?.cancel()
        notice = nil
        skipNoticeShown = false
        guard let sponsorBlock else { return }
        segmentsTask = Task {
            let segments = await sponsorBlock.segments(for: videoId, preferCached: preferCached)
            guard !Task.isCancelled, item?.videoId == videoId else { return }
            skipper = SponsorSkipper(segments: segments, enabled: SponsorBlock.enabledCategories(.standard))
        }
    }

    private func skip(_ segment: SponsorSegment) {
        seek(to: segment.end)
        let name = SponsorBlock.categories.first { $0.id == segment.category }?.title ?? segment.category
        showNotice("Skipped \(name) · \(headGestures?.isListening == true ? "U or shake" : "U") to undo")
        skipNoticeShown = true
    }

    private func showNotice(_ text: String) {
        notice = text
        skipNoticeShown = false
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled {
                notice = nil
                skipNoticeShown = false
            }
        }
    }

    // MARK: Head gestures

    private func syncHeadTracking() {
        headGestures?.playerChanged(open: item != nil && (isPresented || isMini))
    }

    private var hasNext: Bool {
        queue.map { $0.position + 1 < $0.count } ?? (Self.upNextEnabled && !upNext.isEmpty)
    }

    /// Nod plays or pauses, shake goes to the next video, a held tilt seeks and repeats, faster the longer it's held.
    /// While a skip's notice is up, a shake undoes the skip and a nod keeps it. ⌘Z takes a gesture back for a few
    /// seconds; what happens after a gesture is what the recogniser learns from.
    private func headOutput(_ output: HeadGestureRecognizer.Output) {
        // Nodding along in another app does nothing.
        guard isPresented || isMini, NSApp?.isActive == true else { return }
        switch output {
        case .nearMiss(let label, let features):
            nearMiss = (label, features, .now)
        case .tiltNearMiss(let left):
            tiltNearMiss = (left, .now)
        case .gesture(.nod, let features):
            if skipNoticeShown {
                noticeTask?.cancel()
                notice = nil
                skipNoticeShown = false
                return
            }
            let wasPaused = isPaused
            act(.togglePause)
            remember(GestureAction(effect: .pause, learnt: features.map { (.nod, $0) }))
            showNotice("Nod: \(wasPaused ? "playing" : "paused") · ⌘Z to undo")
        case .gesture(.shake, let features):
            if skipNoticeShown { return act(.undoSkip) }
            guard let from = item, hasNext else { return }
            let inQueue = queue != nil
            act(.next)
            remember(GestureAction(effect: .next(from: from, inQueue: inQueue), learnt: features.map { (.shake, $0) }))
            showNotice("Shake: next video · ⌘Z to undo")
        case .gesture(let tilt, _):
            guard let seconds = tilt.seekSeconds else { return }
            let left = seconds < 0
            if let last = lastGesture, case .seek = last.effect, last.tiltLeft == left,
               ContinuousClock.now - last.at < Self.tiltRunGap {
                // The same hold: one ⌘Z takes all of it back.
                lastGesture?.at = .now
                lastGesture?.seeks += 1
                settleGestureLater()
            } else {
                remember(GestureAction(effect: .seek(from: position), tiltLeft: left))
            }
            act(.seek(seconds))
            showNotice("Tilt: \(left ? "back" : "forward") · ⌘Z to undo")
        }
    }

    private func remember(_ action: GestureAction) {
        lastGesture = action
        nearMiss = nil
        tiltNearMiss = nil
        settleGestureLater()
    }

    /// A gesture left standing is learnt as one that was meant.
    private func settleGestureLater() {
        gestureSettle?.cancel()
        gestureSettle = Task { [weak self] in
            try? await Task.sleep(for: Self.gestureUndoWindow)
            guard !Task.isCancelled, let self, let g = self.lastGesture else { return }
            self.lastGesture = nil
            if let l = g.learnt { self.headGestures?.learn { $0.learn(l.features, as: l.label, source: .confirmed) } }
        }
    }

    /// ⌘Z: puts back what the last gesture changed and teaches the recogniser it wasn't meant.
    private func undoGesture() {
        guard let g = lastGesture else { return }
        lastGesture = nil
        gestureSettle?.cancel()
        switch g.effect {
        case .pause: player.perform(.togglePause)
        case .seek(let from): seek(to: from)
        case .next(var from, let inQueue):
            if inQueue, queue != nil {
                advance { $0.previous() }
            } else {
                from.startAt = nil   // resume where it was left
                open(from)
            }
        }
        unlearn(g)
        showNotice("Undone")
    }

    /// Learns that `g` wasn't meant. False when there was nothing to learn: a long tilt hold was deliberate, even if
    /// it went too far.
    @discardableResult private func unlearn(_ g: GestureAction) -> Bool {
        if let l = g.learnt {
            headGestures?.learn { $0.learn(l.features, as: .none, source: .undone) }
            return true
        }
        guard g.seeks <= 2 else { return false }
        headGestures?.learn { $0.tiltUndone(left: g.tiltLeft) }
        return true
    }

    /// What the keyboard does right after a gesture, or a near miss, says whether it was meant: the opposite key
    /// straight after a gesture takes it back by hand, and the same action's key after a near miss is what the
    /// movement was for.
    private func learnFromManual(_ c: PlayerCommand) {
        let now = ContinuousClock.now
        if let g = lastGesture, now - g.at < Self.gestureReversalWindow {
            let reversed = switch (g.effect, c) {
            case (.pause, .togglePause), (.next, .previous): true
            case (.seek, .seek(let d)): (d < 0) != g.tiltLeft
            default: false
            }
            if reversed {
                lastGesture = nil
                gestureSettle?.cancel()
                unlearn(g)
                return
            }
        }
        if let m = nearMiss, now - m.at < Self.nearMissWindow,
           (m.label == .nod && c == .togglePause) || (m.label == .shake && c == .next) {
            nearMiss = nil
            headGestures?.learn { $0.learn(m.features, as: m.label, source: .corrected) }
        }
        if let m = tiltNearMiss, now - m.at < Self.nearMissWindow, case .seek(let d) = c, (d < 0) == m.left {
            tiltNearMiss = nil
            headGestures?.learn { $0.tiltCorrected(left: m.left) }
        }
    }

    private func buffering(_ waiting: Bool) {
        isBuffering = waiting
        if waiting { stalledAt = .now; return }
        guard let stalledAt else { return }
        self.stalledAt = nil
        logger.info("PLAYTIMING stall=\(Int((ContinuousClock.now - stalledAt) / .milliseconds(1)), privacy: .public) at=\(Int(self.position), privacy: .public)")
    }

    private func firstFrame() {
        guard phase == .loading else { return }
        phase = .playing
        // Now, not at open: the video has started, so these don't compete with it, and they're usually ready before
        // the panel opens.
        if Self.commentsEnabled { loadCommentsIfNeeded() }
        if Self.upNextEnabled { loadUpNextIfNeeded() }
        if let queue, queue.position + 1 < queue.count {
            var upcoming = queue
            if let next = upcoming.next() { prefetch(next.videoId) }
        }
        let total = Int((ContinuousClock.now - openedAt) / .milliseconds(1))
        let line = "PLAYTIMING open→firstFrame=\(total) resolve=\(resolveMs) cached=\(cached)"
        logger.info("\(line, privacy: .public)")
        if UserDefaults.standard.bool(forKey: "playtiming") { FileHandle.standardError.write(Data((line + "\n").utf8)) }
    }

    /// End of file: only a real end of the file now playing advances the queue; a dropped stream shows an error.
    private func endOfFile() {
        let hasNext = queue.map { $0.position + 1 < $0.count } ?? false
        switch PlaybackEnd.decide(isPlaying: phase == .playing, fileLoaded: fileLoaded, position: position, duration: duration,
                                  streamFailure: player.streamFailure, hasNext: hasNext) {
        case .ignore: break
        case .stay:
            saveHistory()
            reportIfWatched()
            leaveFullscreen()
        case .advance: advance { $0.next() }   // start() saves the history
        case .failed(let message):
            saveHistory()
            player.stop()
            loadFailed(message)
        }
    }

    private func loadFailed(_ message: String) {
        guard loaded else { return }
        if message.contains("403"), !retriedRefused, let videoId = item?.videoId {
            // Usually stale URLs (resolved on another network, or kept since an earlier launch): resolve afresh once.
            retriedRefused = true
            let resolver = resolver
            Task {
                await resolver.invalidate(videoId)
                guard item?.videoId == videoId else { return }
                reload()
            }
            return
        }
        phase = .failed(message.contains("403") ? .other("YouTube refused the stream. Try again.") : .other(message))
    }
}

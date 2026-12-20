import AVFoundation
import AVKit
import MatineeKit
import MediaPlayer
import Observation
import os

@MainActor @Observable
final class PlayerController: NSObject {
    enum Phase: Equatable {
        case idle
        case resolving
        case waiting(seconds: Int)
        case loading
        case playing
        case failed(PlaybackFailure)
    }

    struct Item: Equatable, Identifiable {
        let videoId: String
        /// Original title saved to history.
        var title: String
        var channelName: String
        var channelId: String?
        var lengthSeconds: Int?
        let publishedAt: Date?
        /// DeArrow title shown in UI and Now Playing only.
        var displayTitle: String? = nil
        var thumbnailURL: URL? = nil
        /// Explicit start position (e.g. `t=` from a pasted link), overriding history resume.
        var startAt: Double? = nil

        var id: String { videoId }
        var shownTitle: String { displayTitle ?? title }
    }

    enum SelectedSubtitle: Equatable {
        case off
        case native(AVMediaSelectionOption)
        case json3(SubtitleTrack)
    }

    private static let log = Logger(subsystem: "local.kirakirag.matinee.ios", category: "player")

    let avPlayer = AVPlayer()
    @ObservationIgnored private let worker: WorkerClient
    @ObservationIgnored private let history: HistoryModel
    @ObservationIgnored private let sponsorBlock: SponsorBlockService
    @ObservationIgnored private let hlsCache: HLSStreamCache
    @ObservationIgnored private let prefetcher: StreamPrefetcher
    @ObservationIgnored private let downloads: DownloadManager
    @ObservationIgnored private var session = PlaybackSession()
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var segmentsTask: Task<Void, Never>?
    @ObservationIgnored private var subtitleTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var skipper: SponsorSkipper?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var statusObserver: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObserver: NSKeyValueObservation?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var failObserver: NSObjectProtocol?
    @ObservationIgnored private var pipController: AVPictureInPictureController?
    @ObservationIgnored private var pipPossibleObserver: NSKeyValueObservation?
    @ObservationIgnored private var pipStartedForDismiss = false
    @ObservationIgnored private var remoteCommandsRegistered = false
    @ObservationIgnored private var lastNowPlayingUpdate = ContinuousClock.now
    @ObservationIgnored private var lastNowPlayingRate: Float = -1
    @ObservationIgnored private var lastNowPlayingTitle = ""
    @ObservationIgnored private var lastHistorySave = Date.distantPast
    @ObservationIgnored private var hasReportedTime = false
    @ObservationIgnored private var currentStream: HLSStream?
    @ObservationIgnored private var pendingSeek: UUID?
    @ObservationIgnored private var queue: PlayQueue<Item>?
    @ObservationIgnored private var queueToken = 0
    @ObservationIgnored private var audibleGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var legibleGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var subtitleCues: [SubtitleCues.Cue] = []
    @ObservationIgnored private var openedAt: ContinuousClock.Instant = .now
    @ObservationIgnored private var didLogFirstFrame = false
    @ObservationIgnored private var didPrefetchNext = false
    @ObservationIgnored private var playingLocalFile = false
    @ObservationIgnored var onOpen: (() -> Void)?
    @ObservationIgnored var onHistoryChanged: (() -> Void)?
    @ObservationIgnored var onWatched: ((String) -> Void)?
    @ObservationIgnored var onOpenChannel: ((ChannelRef, String) -> Void)?

    private(set) var item: Item?
    private(set) var phase: Phase = .idle
    var isPresented = false
    private(set) var position: Double = 0
    private(set) var duration: Double?
    private(set) var isPaused = false
    private(set) var isBuffering = false
    private(set) var speed: Float = 1.0

    // Queue
    private(set) var queueInfo: (position: Int, count: Int)?
    private(set) var queueTitle: String?
    var hasNext: Bool { queue.map { $0.position + 1 < $0.count } ?? false }
    var hasPrevious: Bool { queue.map { $0.position > 0 } ?? false }

    private func nextQueueItem() -> Item? {
        guard var q = queue else { return nil }
        return q.next()
    }

    // Quality & Audio
    private(set) var qualities: [Int] = []
    private(set) var selectedMaxHeight: Int? = nil
    private(set) var audioOptions: [AVMediaSelectionOption] = []
    private(set) var selectedAudioOption: AVMediaSelectionOption?

    // Subtitles
    private(set) var nativeSubtitleOptions: [AVMediaSelectionOption] = []
    private(set) var json3SubtitleTracks: [SubtitleTrack] = []
    private(set) var selectedSubtitle: SelectedSubtitle = .off
    private(set) var currentSubtitleText: String?
    private(set) var isLoadingSubtitle = false

    // SponsorBlock
    private(set) var notice: String?
    private(set) var canUndoSkip = false

    // PiP
    private(set) var isPiPSupported = AVPictureInPictureController.isPictureInPictureSupported()
    private(set) var isPiPPossible = false
    private(set) var isPiPActive = false
    private(set) var isStartingPiP = false
    private(set) var usingProgressiveFallback = false

    var currentURL: URL? { currentStream?.hlsURL ?? currentStream?.progressiveURL }
    var isPlayingOffline: Bool { playingLocalFile }
    var currentDownloadState: Download.State? { item.flatMap { downloads.state(for: $0.videoId) } }

    func downloadCurrent(maxHeight: Int? = nil) {
        guard let item else { return }
        downloads.save(
            videoId: item.videoId,
            title: item.title,
            channelName: item.channelName,
            channelId: item.channelId,
            lengthSeconds: item.lengthSeconds ?? duration.map { Int($0) },
            maxHeight: maxHeight
        )
    }

    private static var defaultMaxHeight: Int? {
        let h = UserDefaults.standard.integer(forKey: "defaultQuality")
        return h > 0 ? h : nil
    }

    private static var subtitleLanguage: String {
        get { UserDefaults.standard.string(forKey: "subtitleLanguage") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "subtitleLanguage") }
    }

    private static var audioLanguage: String {
        get { UserDefaults.standard.string(forKey: "audioLanguage") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "audioLanguage") }
    }

    init(worker: WorkerClient, history: HistoryModel, sponsorBlock: SponsorBlockService,
         hlsCache: HLSStreamCache, prefetcher: StreamPrefetcher, downloads: DownloadManager) {
        self.worker = worker
        self.history = history
        self.sponsorBlock = sponsorBlock
        self.hlsCache = hlsCache
        self.prefetcher = prefetcher
        self.downloads = downloads
        super.init()
        configureAudioSession()
        observePlayer()
        registerRemoteCommands()
        #if DEBUG
        avPlayer.isMuted = UserDefaults.standard.bool(forKey: "debugMute")   // silent automated tests
        #endif
    }

    // MARK: Opening & Queue

    func open(_ item: Item) {
        queueToken += 1
        queue = nil
        queueInfo = nil
        queueTitle = nil
        start(item)
    }

    @discardableResult
    func open(_ items: [Item], start index: Int, title: String? = nil) -> Int {
        queueToken += 1
        let q = PlayQueue(items, start: index)
        guard let first = q.current else { return queueToken }
        queue = q
        queueTitle = title
        publishQueue()
        start(first)
        return queueToken
    }

    func appendToQueue(_ items: [Item], token: Int) {
        guard token == queueToken, var q = queue, !items.isEmpty else { return }
        q.append(contentsOf: items)
        queue = q
        publishQueue()
    }

    func isCurrentQueue(_ token: Int) -> Bool {
        token == queueToken && queue != nil
    }

    func playNext() {
        guard var q = queue, let next = q.next() else { return }
        queue = q
        publishQueue()
        start(next)
    }

    func playPrevious() {
        guard var q = queue, let prev = q.previous() else { return }
        queue = q
        publishQueue()
        start(prev)
    }

    private func publishQueue() {
        queueInfo = queue.map { (position: $0.position, count: $0.count) }
        updateRemoteQueueCommands()
    }

    private func start(_ item: Item) {
        onOpen?()
        saveHistory()
        reportIfWatched()
        openTask?.cancel()
        segmentsTask?.cancel()
        subtitleTask?.cancel()
        noticeTask?.cancel()
        let token = session.begin()
        self.openedAt = PerfLog.now()
        self.didLogFirstFrame = false
        self.didPrefetchNext = false
        self.playingLocalFile = false
        self.item = item
        self.isPresented = true
        self.phase = .resolving
        self.position = 0
        self.duration = item.lengthSeconds.map(Double.init)
        self.isPaused = false
        self.isBuffering = false
        self.qualities = []
        self.selectedMaxHeight = Self.defaultMaxHeight
        self.audibleGroup = nil
        self.legibleGroup = nil
        self.audioOptions = []
        self.selectedAudioOption = nil
        self.nativeSubtitleOptions = []
        self.json3SubtitleTracks = []
        self.selectedSubtitle = .off
        self.subtitleCues = []
        self.currentSubtitleText = nil
        self.isLoadingSubtitle = false
        self.skipper = nil
        self.notice = nil
        self.canUndoSkip = false
        self.currentStream = nil
        self.usingProgressiveFallback = false
        self.hasReportedTime = false
        self.lastHistorySave = .distantPast

        clearItemObservers()
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        clearNowPlaying()
        updateRemoteQueueCommands()

        openTask = Task {
            await prefetcher.cancel(keeping: item.videoId)
            guard session.isCurrent(token), !Task.isCancelled else { return }
            await resolveAndPlay(item, token: token)
        }
    }

    func retry() {
        guard let item else { return }
        start(item)
    }

    func close() {
        saveHistory()
        reportIfWatched()
        openTask?.cancel()
        segmentsTask?.cancel()
        subtitleTask?.cancel()
        noticeTask?.cancel()
        _ = session.begin()
        if isPiPActive {
            pipController?.stopPictureInPicture()
        }
        clearItemObservers()
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        isPresented = false
        phase = .idle
        item = nil
        queue = nil
        queueTitle = nil
        publishQueue()
        Task { [prefetcher] in await prefetcher.cancel() }
        currentStream = nil
        isPaused = false
        isBuffering = false
        playingLocalFile = false
        currentSubtitleText = nil
        notice = nil
        canUndoSkip = false
        clearNowPlaying()
        onHistoryChanged?()
    }

    func openCurrentChannel() {
        guard let item, let channelId = item.channelId, ChannelID.isValid(channelId) else { return }
        let name = item.channelName
        close()
        onOpenChannel?(.id(channelId), name)
    }

    // MARK: Transport

    func togglePlayPause() {
        if isPaused { play() } else { pause() }
    }

    func play() {
        configureAudioSession()
        if let duration, duration > 0, position >= duration - 0.5 {
            seek(to: 0)
        }
        isPaused = false
        avPlayer.playImmediately(atRate: speed)
        publishNowPlaying(force: true)
    }

    func pause() {
        isPaused = true
        avPlayer.pause()
        saveHistory()
        publishNowPlaying(force: true)
    }

    func seek(by seconds: Double) {
        seek(to: position + seconds)
    }

    func seek(to target: Double) {
        let clamped: Double
        if let duration, duration > 0 {
            clamped = max(0, min(target, duration))
        } else {
            clamped = max(0, target)
        }
        position = clamped
        updateSubtitleText(at: clamped)
        let request = UUID()
        pendingSeek = request
        let time = CMTime(seconds: clamped, preferredTimescale: 600)
        avPlayer.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.pendingSeek == request else { return }
                self.pendingSeek = nil
                self.publishNowPlaying(force: true)
            }
        }
    }

    func setSpeed(_ rate: Float) {
        speed = rate
        if !isPaused { avPlayer.rate = rate }
        publishNowPlaying(force: true)
    }

    // MARK: Quality, Audio & Subtitles

    func setQuality(maxHeight: Int?) {
        selectedMaxHeight = maxHeight
        guard let currentItem = avPlayer.currentItem else { return }
        applyQualityCap(to: currentItem)
    }

    private func applyQualityCap(to playerItem: AVPlayerItem) {
        if let h = selectedMaxHeight, h > 0 {
            playerItem.preferredMaximumResolution = CGSize(width: Double(h) * 16.0 / 9.0, height: Double(h))
        } else {
            playerItem.preferredMaximumResolution = .zero
        }
    }

    func setAudioOption(_ option: AVMediaSelectionOption) {
        guard let group = audibleGroup, let currentItem = avPlayer.currentItem else { return }
        currentItem.select(option, in: group)
        selectedAudioOption = option
        if let tag = option.extendedLanguageTag {
            let isDefault = (group.defaultOption == option)
            Self.audioLanguage = isDefault ? "" : tag
        }
    }

    func setSubtitle(_ choice: SelectedSubtitle) {
        subtitleTask?.cancel()
        selectedSubtitle = choice
        subtitleCues = []
        currentSubtitleText = nil
        isLoadingSubtitle = false

        switch choice {
        case .off:
            Self.subtitleLanguage = ""
            if let group = legibleGroup {
                avPlayer.currentItem?.select(nil, in: group)
            }
        case .native(let option):
            Self.subtitleLanguage = option.extendedLanguageTag ?? ""
            if let group = legibleGroup {
                avPlayer.currentItem?.select(option, in: group)
            }
        case .json3(let track):
            Self.subtitleLanguage = track.lang
            if let group = legibleGroup {
                avPlayer.currentItem?.select(nil, in: group)
            }
            loadJSON3Subtitles(track)
        }
    }

    private func loadJSON3Subtitles(_ track: SubtitleTrack) {
        guard track.isAcceptable, let videoId = item?.videoId else { return }
        let token = session.token
        let downloadsDir = downloads.directory
        isLoadingSubtitle = true
        subtitleTask = Task {
            do {
                let cues: [SubtitleCues.Cue]
                // Prefer locally saved `.srt` from Downloads so subtitles work offline with zero network calls.
                let lang = track.lang.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(35)
                let savedSRT = downloadsDir.appending(path: "\(videoId).\(lang)\(track.auto ? ".auto" : "").srt")
                if FileManager.default.fileExists(atPath: savedSRT.path),
                   let data = try? Data(contentsOf: savedSRT) {
                    cues = SRTParser.parse(data)
                } else {
                    let (data, response) = try await PrivateHTTP.session.data(from: track.url)
                    guard !Task.isCancelled, self.session.isCurrent(token), self.item?.videoId == videoId else { return }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status != 429 else { throw SubtitleError.throttled }
                    guard status == 200 else { throw SubtitleError.http(status) }
                    guard let parsed = SubtitleCues.parse(json3: data, rollUp: track.auto) else {
                        throw SubtitleError.unreadable
                    }
                    cues = parsed
                }
                guard !Task.isCancelled, self.session.isCurrent(token), self.item?.videoId == videoId else { return }
                self.subtitleCues = cues
                self.isLoadingSubtitle = false
                self.updateSubtitleText(at: self.position)
            } catch is CancellationError {
                return
            } catch {
                guard self.session.isCurrent(token) else { return }
                self.isLoadingSubtitle = false
                self.selectedSubtitle = .off
                self.showNotice(error.localizedDescription, undoable: false)
            }
        }
    }

    private func updateSubtitleText(at time: Double) {
        guard case .json3 = selectedSubtitle, !subtitleCues.isEmpty else {
            if currentSubtitleText != nil { currentSubtitleText = nil }
            return
        }
        // Binary search for the active cue.
        var low = 0
        var high = subtitleCues.count - 1
        var matched: String?
        while low <= high {
            let mid = (low + high) / 2
            let cue = subtitleCues[mid]
            if time < cue.start {
                high = mid - 1
            } else if time >= cue.end {
                low = mid + 1
            } else {
                matched = cue.text
                break
            }
        }
        if currentSubtitleText != matched {
            currentSubtitleText = matched
        }
    }

    private func adoptMediaTracks(for asset: AVURLAsset, playerItem: AVPlayerItem, hls: HLSStream, token: Int) async {
        async let audibleLoad = try? asset.loadMediaSelectionGroup(for: .audible)
        async let legibleLoad = try? asset.loadMediaSelectionGroup(for: .legible)
        let (audible, legible) = await (audibleLoad, legibleLoad)
        guard session.isCurrent(token), avPlayer.currentItem === playerItem else { return }

        audibleGroup = audible
        if let audible, audible.options.count > 1 {
            audioOptions = audible.options
            let preferred = Self.audioLanguage
            if !preferred.isEmpty,
               let match = Self.matchingOption(in: audible.options, preferred: preferred) {
                playerItem.select(match, in: audible)
                selectedAudioOption = match
            } else {
                selectedAudioOption = playerItem.currentMediaSelection.selectedMediaOption(in: audible) ?? audible.defaultOption ?? audible.options.first
            }
        }

        legibleGroup = legible
        nativeSubtitleOptions = legible?.options ?? []
        json3SubtitleTracks = hls.subtitles.filter(\.isAcceptable)

        let preferredSub = Self.subtitleLanguage
        guard !preferredSub.isEmpty else { return }
        if let legible, let match = Self.matchingOption(in: legible.options, preferred: preferredSub) {
            setSubtitle(.native(match))
        } else if let track = TrackChoice.subtitles(json3SubtitleTracks, preferred: preferredSub) {
            setSubtitle(.json3(track))
        }
    }

    private static func matchingOption(in options: [AVMediaSelectionOption], preferred: String) -> AVMediaSelectionOption? {
        if let exact = options.first(where: { $0.extendedLanguageTag?.caseInsensitiveCompare(preferred) == .orderedSame }) {
            return exact
        }
        let base = preferred.prefix { $0 != "-" && $0 != "_" }
        return options.first(where: {
            guard let tag = $0.extendedLanguageTag else { return false }
            return tag.prefix { $0 != "-" && $0 != "_" }.caseInsensitiveCompare(base) == .orderedSame
        })
    }

    // MARK: SponsorBlock

    private func loadSponsorSegments(for videoId: String, token: Int, preferCached: Bool) {
        let service = sponsorBlock
        segmentsTask = Task {
            let segments = await service.segments(for: videoId, preferCached: preferCached)
            guard !Task.isCancelled, self.session.isCurrent(token), self.item?.videoId == videoId else { return }
            self.skipper = SponsorSkipper(segments: segments, enabled: SponsorBlock.enabledCategories(.standard))
        }
    }

    func undoSkip() {
        guard let start = skipper?.undo() else { return }
        seek(to: start)
        noticeTask?.cancel()
        notice = nil
        canUndoSkip = false
    }

    private func showNotice(_ text: String, undoable: Bool) {
        notice = text
        canUndoSkip = undoable
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self.notice = nil
            self.canUndoSkip = false
        }
    }

    // MARK: History

    private func resumePosition(for item: Item) async -> Double {
        guard let entry = await history.entry(for: item.videoId), entry.positionSeconds > 10 else { return 0 }
        if let total = item.lengthSeconds ?? entry.lengthSeconds, entry.positionSeconds >= Double(total) - 15 { return 0 }
        return entry.positionSeconds
    }

    private func reportIfWatched() {
        guard let item, hasReportedTime,
              DownloadCache.isFinished(position: position, length: item.lengthSeconds ?? duration.map { Int($0) }) else { return }
        onWatched?(item.videoId)
    }

    func saveHistory() {
        guard let item, hasReportedTime, !item.title.isEmpty else { return }
        let length = item.lengthSeconds ?? duration.map { Int($0) }
        let entry = HistoryEntry(
            videoId: item.videoId,
            title: item.title,
            channelId: item.channelId,
            channelName: item.channelName,
            lengthSeconds: length,
            publishedAt: item.publishedAt,
            watchedAt: .now,
            positionSeconds: position
        )
        lastHistorySave = .now
        history.record(entry)
    }

    // MARK: Picture in Picture

    func attach(playerLayer: AVPlayerLayer) {
        guard isPiPSupported else { return }
        if pipController?.playerLayer === playerLayer { return }
        pipPossibleObserver?.invalidate()
        let controller = AVPictureInPictureController(playerLayer: playerLayer)
        controller?.delegate = self
        controller?.canStartPictureInPictureAutomaticallyFromInline = true
        pipController = controller
        isPiPPossible = controller?.isPictureInPicturePossible ?? false
        pipPossibleObserver = controller?.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, change in
            let possible = change.newValue ?? false
            Task { @MainActor in self?.isPiPPossible = possible }
        }
    }

    func togglePiP() {
        guard let pipController else { return }
        if pipController.isPictureInPictureActive {
            pipController.stopPictureInPicture()
        } else if pipController.isPictureInPicturePossible {
            pipStartedForDismiss = true
            isStartingPiP = true
            pipController.startPictureInPicture()
        }
    }

    func handleScenePhaseChanged(toBackground: Bool) {
        if toBackground {
            saveHistory()
            if !isPiPActive, phase == .playing, !isPaused {
                configureAudioSession()
            }
        }
    }

    // MARK: Resolution

    private func resolveAndPlay(_ item: Item, token: Int) async {
        let local = downloads.localCopy(for: item.videoId)
        loadSponsorSegments(for: item.videoId, token: token, preferCached: local != nil)
        // Play a finished local download straight from disk (works completely offline, zero yt-dlp wait).
        if let (localURL, download) = local {
            // Pasted links have only an ID. With no network resolve, the download supplies the
            // metadata required by the player, Now Playing and History.
            var current = item
            if current.title.isEmpty { current.title = download.title }
            if current.channelName.isEmpty { current.channelName = download.channelName }
            if current.channelId == nil { current.channelId = download.channelId }
            if current.lengthSeconds == nil { current.lengthSeconds = download.lengthSeconds }
            self.item = current
            duration = current.lengthSeconds.map(Double.init)
            playingLocalFile = true
            usingProgressiveFallback = false
            let savedSubs = SubtitleStore.saved(videoId: item.videoId, in: downloads.directory)
            json3SubtitleTracks = savedSubs
            let startPosition: Double
            if let explicit = item.startAt {
                startPosition = explicit
            } else {
                startPosition = await resumePosition(for: current)
            }
            guard session.isCurrent(token) else { return }
            position = startPosition
            phase = .loading
            PerfLog.mark("resolveDone", detail: "play=\(token) source=local ms=\(PerfLog.ms(since: openedAt))")
            load(url: localURL, hls: nil, startAt: startPosition, token: token)
            if !Self.subtitleLanguage.isEmpty, let track = TrackChoice.subtitles(savedSubs, preferred: Self.subtitleLanguage) {
                setSubtitle(.json3(track))
            }
            return
        }

        do {
            let hls: HLSStream
            let cacheHit: Bool
            if let cached = hlsCache.get(item.videoId) {
                hls = cached
                cacheHit = true
            } else {
                hls = try await prefetcher.stream(for: item.videoId)
                guard session.isCurrent(token) else { return }
                cacheHit = false
            }
            guard session.isCurrent(token) else { return }
            PerfLog.mark("resolveDone", detail: "play=\(token) cache=\(cacheHit ? "hit" : "miss") ms=\(PerfLog.ms(since: openedAt))")
            Self.log.info("resolved play=\(token, privacy: .public) cache=\(cacheHit, privacy: .public) hls=\(hls.hlsURL != nil, privacy: .public) prog=\(hls.progressiveURL != nil, privacy: .public) qualities=\(hls.qualities, privacy: .public) subs=\(hls.subtitles.count, privacy: .public)")

            if var current = self.item, current.videoId == item.videoId {
                if current.title.isEmpty, let title = hls.title { current.title = title }
                if current.channelName.isEmpty, let channel = hls.channel { current.channelName = channel }
                if current.channelId == nil, let channelId = hls.channelId { current.channelId = channelId }
                if current.lengthSeconds == nil, let d = hls.duration { current.lengthSeconds = Int(d) }
                self.item = current
                if self.duration == nil, let d = hls.duration { self.duration = d }
            }

            while let n = StartDelay.seconds(until: hls.availableAt, now: .now) {
                phase = .waiting(seconds: n)
                let remaining = hls.availableAt?.timeIntervalSinceNow ?? 0
                try await Task.sleep(for: .seconds(min(1, max(0.2, remaining + 0.3))))
                guard session.isCurrent(token) else { return }
            }

            let url: URL
            if let hlsURL = hls.hlsURL, hlsURL.scheme == "https" {
                url = hlsURL
                usingProgressiveFallback = false
            } else if let progURL = hls.progressiveURL, progURL.scheme == "https" {
                url = progURL
                usingProgressiveFallback = true
            } else {
                hlsCache.remove(item.videoId)
                phase = .failed(.other("No playable stream found."))
                return
            }

            currentStream = hls
            qualities = hls.qualities
            let startPosition: Double
            if let explicit = item.startAt {
                startPosition = explicit
            } else {
                startPosition = await resumePosition(for: self.item ?? item)
            }
            guard session.isCurrent(token) else { return }
            position = startPosition
            phase = .loading
            load(url: url, hls: hls, startAt: startPosition, token: token)
        } catch is CancellationError {
            return
        } catch {
            guard session.isCurrent(token) else { return }
            hlsCache.remove(item.videoId)
            Self.log.error("resolve failed for play=\(token, privacy: .public): \(error.localizedDescription, privacy: .private)")
            phase = .failed(PlaybackFailure.classify(error))
        }
    }

    private func clearItemObservers() {
        pendingSeek = nil
        statusObserver?.invalidate()
        statusObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        endObserver = nil
        failObserver = nil
    }

    private func load(url: URL, hls: HLSStream?, startAt: Double, token: Int) {
        clearItemObservers()

        let asset: AVURLAsset
        if url.isFileURL {
            asset = AVURLAsset(url: url)
        } else {
            #if DEBUG
            asset = AVURLAsset(url: DebugRelay.wrap(url))
            #else
            asset = AVURLAsset(url: url)
            #endif
        }
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = 5
        applyQualityCap(to: playerItem)

        statusObserver = playerItem.observe(\.status, options: [.new]) { [weak self] item, _ in
            let status = item.status
            let error = item.error
            Task { @MainActor in
                // Progressive fallback replaces the item without starting a new playback session.
                guard let self, self.session.isCurrent(token), self.avPlayer.currentItem === item else { return }
                switch status {
                case .readyToPlay:
                    PerfLog.mark("readyToPlay", detail: "play=\(self.session.token) source=\(self.playingLocalFile ? "local" : "remote") ms=\(PerfLog.ms(since: self.openedAt))")
                    let secs = item.duration.seconds
                    if secs.isFinite, secs > 0 { self.duration = secs }
                    if startAt > 1 {
                        self.seek(to: startAt)
                    }
                    self.phase = .playing
                    if !self.isPaused {
                        self.avPlayer.playImmediately(atRate: self.speed)
                    }
                    self.publishNowPlaying(force: true)
                    if let hls {
                        Task {
                            await self.adoptMediaTracks(for: asset, playerItem: item, hls: hls, token: token)
                        }
                    }
                case .failed:
                    if !self.playingLocalFile, !self.usingProgressiveFallback,
                       let prog = self.currentStream?.progressiveURL, prog.scheme == "https" {
                        Self.log.info("HLS failed, falling back to progressive stream")
                        self.usingProgressiveFallback = true
                        self.load(url: prog, hls: hls, startAt: self.position, token: token)
                    } else {
                        if let vid = self.item?.videoId, !self.playingLocalFile {
                            self.hlsCache.remove(vid)
                        }
                        self.phase = .failed(.other(error?.localizedDescription ?? "Playback failed."))
                    }
                default:
                    break
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: playerItem,
            queue: .main
        ) { [weak self, weak playerItem] _ in
            Task { @MainActor in
                guard let self, let playerItem, self.session.isCurrent(token),
                      self.avPlayer.currentItem === playerItem else { return }
                if let d = self.duration { self.position = d }
                self.saveHistory()
                if self.hasNext {
                    self.playNext()
                } else {
                    self.isPaused = true
                    self.publishNowPlaying(force: true)
                }
            }
        }

        failObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: playerItem,
            queue: .main
        ) { [weak self, weak playerItem] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in
                guard let self, let playerItem, self.session.isCurrent(token),
                      self.avPlayer.currentItem === playerItem else { return }
                self.saveHistory()
                self.phase = .failed(.other(err?.localizedDescription ?? "Playback stopped."))
            }
        }

        avPlayer.replaceCurrentItem(with: playerItem)
        configureAudioSession()
    }

    private func observePlayer() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.pendingSeek == nil, self.phase == .playing else { return }
                let secs = time.seconds
                guard secs.isFinite, secs >= 0 else { return }
                let isFirst = !self.hasReportedTime
                self.hasReportedTime = true
                if !self.didLogFirstFrame {
                    self.didLogFirstFrame = true
                    PerfLog.mark("firstFrame", detail: "play=\(self.session.token) source=\(self.playingLocalFile ? "local" : "remote") ms=\(PerfLog.ms(since: self.openedAt))")
                }
                if !self.didPrefetchNext, secs > 3, let nextItem = self.nextQueueItem() {
                    self.didPrefetchNext = true
                    Task { await self.prefetcher.prefetch(nextItem.videoId) }
                }
                self.position = secs
                if let d = self.avPlayer.currentItem?.duration.seconds, d.isFinite, d > 0 {
                    self.duration = d
                }
                self.updateSubtitleText(at: secs)
                if let segment = self.skipper?.check(position: secs) {
                    let name = SponsorBlock.categories.first { $0.id == segment.category }?.title ?? segment.category
                    self.seek(to: segment.end)
                    self.showNotice("Skipped \(name)", undoable: true)
                }
                if isFirst || Date.now.timeIntervalSince(self.lastHistorySave) >= 10 {
                    self.saveHistory()
                }
                self.publishNowPlaying(force: false)
            }
        }

        timeControlObserver = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in
                guard let self, self.item != nil, self.avPlayer.timeControlStatus == status else { return }
                switch status {
                case .playing:
                    self.isBuffering = false
                    if self.phase == .loading { self.phase = .playing }
                    self.isPaused = false
                case .waitingToPlayAtSpecifiedRate:
                    self.isBuffering = true
                case .paused:
                    self.isBuffering = false
                @unknown default:
                    break
                }
                self.publishNowPlaying(force: true)
            }
        }
    }

    // MARK: Audio Session & Now Playing

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
        } catch {
            Self.log.error("audio session error: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func registerRemoteCommands() {
        guard !remoteCommandsRegistered else { return }
        remoteCommandsRegistered = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.item != nil else { return .noActionableNowPlayingItem }
                self.play()
                return .success
            }
        }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.item != nil else { return .noActionableNowPlayingItem }
                self.pause()
                return .success
            }
        }
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.item != nil else { return .noActionableNowPlayingItem }
                self.togglePlayPause()
                return .success
            }
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.hasNext else { return .noActionableNowPlayingItem }
                self.playNext()
                return .success
            }
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.hasPrevious else { return .noActionableNowPlayingItem }
                self.playPrevious()
                return .success
            }
        }
        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.item != nil else { return .noActionableNowPlayingItem }
                let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
                self.seek(by: interval)
                return .success
            }
        }
        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.item != nil else { return .noActionableNowPlayingItem }
                let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
                self.seek(by: -interval)
                return .success
            }
        }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.item != nil,
                      let e = event as? MPChangePlaybackPositionCommandEvent else { return .noActionableNowPlayingItem }
                self.seek(to: e.positionTime)
                return .success
            }
        }
        updateRemoteQueueCommands()
    }

    private func updateRemoteQueueCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = hasNext
        center.previousTrackCommand.isEnabled = hasPrevious
    }

    private func publishNowPlaying(force: Bool) {
        let center = MPNowPlayingInfoCenter.default()
        guard let item else {
            clearNowPlaying()
            return
        }
        let rate: Float = (isPaused || phase != .playing) ? 0 : speed
        let title = item.shownTitle
        let elapsed = ContinuousClock.now - lastNowPlayingUpdate
        if !force, rate == lastNowPlayingRate, title == lastNowPlayingTitle, elapsed < .seconds(1) {
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: item.channelName,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        if let duration, duration.isFinite, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        center.nowPlayingInfo = info
        center.playbackState = rate > 0 ? .playing : .paused
        lastNowPlayingUpdate = .now
        lastNowPlayingRate = rate
        lastNowPlayingTitle = title
    }

    private func clearNowPlaying() {
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        lastNowPlayingRate = -1
        lastNowPlayingTitle = ""
    }
}

extension PlayerController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isStartingPiP = false
            self.isPiPActive = true
            if self.pipStartedForDismiss {
                self.pipStartedForDismiss = false
                self.isPresented = false
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor in
            self.isStartingPiP = false
            self.pipStartedForDismiss = false
            Self.log.error("PiP failed to start: \(error.localizedDescription, privacy: .private)")
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = false
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        nonisolated(unsafe) let complete = completionHandler
        Task { @MainActor in
            self.isPresented = true
            complete(true)
        }
    }
}

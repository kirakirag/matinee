import MatineeKit
import SwiftUI

/// Matinee stays running with its window closed (the Dock icon brings the window back), so For You can be ranked
/// while the Mac is idle.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// linkd, the App Intents service, quits apps it launched in the background once Siri is done with them. It can't
    /// identify an app signed without a team, so it takes a running Matinee for one of those. Its requests are refused.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let event = NSAppleEventManager.shared().currentAppleEvent
        guard let pid = event?.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value else { return .terminateNow }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        proc_pidpath(pid, &path, UInt32(path.count))
        return String(cString: path) == "/usr/libexec/linkd" ? .terminateCancel : .terminateNow
    }
}

@main
struct MatineeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var nav: Navigator
    @State private var store: Result<Store, any Error>
    /// Built once here so the services aren't recreated with the views.
    @State private var feed: FeedModel?
    @State private var search: SearchModel?
    @State private var historyDearrow: DeArrowService?
    @State private var worker: WorkerClient
    /// Runs searches and listings, so they never queue behind a video resolve.
    @State private var listWorker: WorkerClient
    /// Saves videos for offline viewing, through its own worker.
    @State private var downloads: DownloadManager?
    /// Owns the app's one MPVPlayer.
    @State private var player: PlaybackController?
    @State private var playbackUnavailable = false
    /// The subscribed channels, toggled with `d` anywhere.
    @State private var subscriptions: Subscriptions?
    /// For You; its related lists are cached and shared with Up next.
    @State private var forYou: ForYouModel?
    /// "Local AI ranking"'s two models, for For You and Settings.
    @State private var localModels: LocalModels
    /// Offline diagnostics leave the keychain and AirPods alone.
    @State private var headGestures: HeadGestureService?
    /// ~/.config/matinee/settings.json, kept the same as the settings both ways.
    @State private var settingsSync: SettingsSync?
    @State private var deviceSync: SyncController?

    init() {
        // Decides the renderer and sets MoltenVK's VK_DRIVER_FILES (setenv) before other threads start.
        _ = MPVPlayer.usesMetal
        // Offline diagnostics must never open or migrate the user's library.
        let diagnostic = KeyBench.isRequested || MPVSelfTest.isRequested
        let store = Result {
            if KeyBench.isRequested { return try KeyBench.seededStore() }
            if diagnostic { return try Store.inMemory() }
            return try Store(path: Store.defaultURL())
        }
        _store = State(initialValue: store)
        let database = try? store.get()
        let offline: DeArrowService.Fetch = { _ in throw URLError(.notConnectedToInternet) }
        // Two at once: the resolver runs at most one prefetch, so opening a video never waits behind it.
        let worker = WorkerClient.bundled(parallel: 2)
        // A prefetched video's first megabyte is fetched too, so Return starts from memory.
        let warmer = StreamWarmer()
        let listWorker = WorkerClient.bundled(parallel: 4)   // a new search never waits behind a page fetch
        _listWorker = State(initialValue: listWorker)
        let feed: FeedModel?
        let search: SearchModel?
        let forYou: ForYouModel?
        let historyDearrow: DeArrowService?
        let player: PlaybackController?
        let sponsorBlock = database.map { SponsorBlockService(store: $0, fetch: diagnostic ? offline : SponsorBlockService.urlSession) }
        if let database {
            let dearrow = DeArrowService(store: database, fetch: diagnostic ? offline : DeArrowService.urlSession)
            let service = diagnostic ? FeedService(store: database, fetch: offline) : FeedService(store: database)
            let suggestions = SuggestionService(fetch: diagnostic ? offline : SuggestionService.urlSession)
            let related = RelatedService(store: database) { id in
                if diagnostic { throw URLError(.notConnectedToInternet) }
                return try await listWorker.related(of: id)
            }
            historyDearrow = dearrow
            feed = FeedModel(store: database, service: service, dearrow: dearrow)
            search = SearchModel(store: database, worker: listWorker, dearrow: dearrow, suggestions: suggestions)
            forYou = ForYouModel(store: database, related: related, dearrow: dearrow)

            let resolver = PlaybackResolver(resolve: { id, clients, maxHeight in
                if diagnostic { throw URLError(.notConnectedToInternet) }
                return try await worker.resolve(id, clients: clients, maxHeight: maxHeight)
            }, onPrefetched: { await warmer.warm($0) }, store: database, isPaused: { BackgroundPause.shared.isActive })
            player = MPVPlayer(streamFetch: warmer.fetch).map {
                PlaybackController(store: database, resolver: resolver, player: $0, sponsorBlock: sponsorBlock)
            }
            player?.loadRelated = { try await related.related($0) }
            _playbackUnavailable = State(initialValue: player == nil)
        } else {
            historyDearrow = nil
            feed = nil
            search = nil
            forYou = nil
            player = nil
        }
        _historyDearrow = State(initialValue: historyDearrow)
        _feed = State(initialValue: feed)
        _search = State(initialValue: search)
        // A third worker, so a download never holds up playback or listings. Progress lines restart its timeout.
        let downloads = database.map {
            DownloadManager(store: $0, worker: WorkerClient.bundled(parallel: 2, timeout: .seconds(60)), sponsorBlock: sponsorBlock)
        }
        _downloads = State(initialValue: downloads)
        let nav = Navigator()
        nav.player = player
        downloads?.onNotice = { [weak nav] in nav?.show(notice: $0) }
        if !diagnostic {
            let sync = SettingsSync { [weak nav] in nav?.show(notice: $0) }
            sync.start()
            _settingsSync = State(initialValue: sync)
            player?.loadComments = { id in try await listWorker.comments(of: id, first: 20) }
            player?.loadMoreComments = { cursor in try await listWorker.moreComments(cursor: cursor, n: 20) }
            player?.loadReplies = { cursor, id in try await listWorker.replies(cursor: cursor, of: id, n: 10) }
        }
        player?.onSaveOffline = { [weak downloads] item in
            downloads?.save(videoId: item.videoId, title: item.title, channelName: item.channelName,
                            channelId: item.channelId, lengthSeconds: item.lengthSeconds)
        }
        player?.onWatched = { [weak downloads] in downloads?.watched($0) }
        downloads?.playing = { [weak player] in player?.item?.videoId }
        player?.onOpenChannel = { [weak nav] ref, name in nav?.push(.channel(ref, name: name)) }
        let subscriptions = database.map { Subscriptions(store: $0, keepUnsubscribed: true) }
        subscriptions?.onChange = { [weak feed] in feed?.subscriptionsChanged() }
        subscriptions?.onNotice = { [weak nav] in nav?.show(notice: $0) }
        player?.onToggleSubscription = { [weak subscriptions] item in
            subscriptions?.toggle(item.channelId, name: item.channelName)
        }
        _subscriptions = State(initialValue: subscriptions)
        search?.subscriptions = subscriptions
        forYou?.subscriptions = subscriptions
        forYou?.session.onError = { [weak nav] in nav?.show(notice: $0) }
        if !diagnostic, let database {
            let sync = SyncController(store: database) { [weak subscriptions, weak feed, weak forYou, weak nav] changes in
                Task {
                    if changes.channels > 0 { await subscriptions?.reload() }
                    if changes.history > 0 { await feed?.reloadProgress() }
                    if changes.history + changes.dismissals + changes.channels > 0 {
                        forYou?.session.invalidate()
                        if nav?.section == .forYou { forYou?.load() }
                    }
                }
            }
            _deviceSync = State(initialValue: sync)
            sync.start()
        }
        let localModels = LocalModels()
        forYou?.localModels = localModels
        forYou?.rankingText.describe = { try await listWorker.descriptions(of: $0) }
        localModels.onReady = { [weak forYou] in forYou?.localModelsChanged() }
        forYou?.isPlaying = { [weak player] in
            guard let player else { return false }
            return player.phase == .resolving || player.phase == .loading || (player.phase == .playing && !player.isPaused)
        }
        if !diagnostic, !ModelSelfTest.isRequested { forYou?.startBackgroundRanking() }
        if !diagnostic, LocalModels.isEnabled, !ModelSelfTest.isRequested { localModels.download() }
        _localModels = State(initialValue: localModels)
        let headGestures = diagnostic ? nil : HeadGestureService()
        player?.headGestures = headGestures
        _headGestures = State(initialValue: headGestures)
        _forYou = State(initialValue: forYou)
        // A video opened alone plays its channel playlist once membership is confirmed. The bench stays offline.
        if !diagnostic, let database, let historyDearrow {
            let finder = ChannelPlaylistFinder(store: database, worker: listWorker, dearrow: historyDearrow)
            player?.onSingleOpen = { [weak player] item, token in
                guard let player else { return }
                finder.find(item.videoId, player: player, token: token)
            }
        }
        _worker = State(initialValue: worker)
        _player = State(initialValue: player)
        _nav = State(initialValue: nav)
        // Closing the window pauses and saves the position (quitting is handled by the controller).
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard window?.canBecomeMain == true else { return }
                player?.dismiss()   // saves history and pauses
            }
        }
    }

    var body: some Scene {
        Window("Matinee", id: "main") {
            RootView(store: store, feed: feed, search: search, historyDearrow: historyDearrow, listWorker: listWorker,
                     forYou: forYou)
                .environment(nav)
                .environment(player)
                .environment(deviceSync)
                .modifier(SyncFileHandler(sync: deviceSync))
                .environment(downloads)
                .environment(subscriptions)
                .environment(localModels)
                .environment(headGestures)
                .frame(minHeight: 500)
                .background(WindowMinimumWidth(width: 760))
                .alert("Playback unavailable", isPresented: $playbackUnavailable) {
                    Button("OK") {}
                } message: {
                    Text("The video player could not start. You can still browse your library and change playback settings.")
                }
                .task {
                    if MPVSelfTest.isRequested { MPVSelfTest.run(playerReady: player != nil); return }
                    await subscriptions?.load()
                    if KeyBench.isRequested { await KeyBench(nav: nav).run(); return }
                    Task { await worker.warmUp() }
                    Task { await listWorker.warmUp() }
                    if let id = WorkerSelfTest.requestedID { await WorkerSelfTest.run(id) }
                    if HeadGestureSelfTest.isRequested { HeadGestureSelfTest.run() }
                    if ModelSelfTest.isRequested { await ModelSelfTest.run(localModels) }
                    #if DEBUG
                    if sidebarProbeEnabled { await probeShots(nav) }
                    #endif
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 720)
        .commands {
            // Lists the global keys. Presses are handled by Navigator's key monitor before the menu sees them.
            CommandMenu("Go") {
                ForEach(Array(AppSection.allCases.enumerated()), id: \.element) { i, s in
                    Button(s.title) { nav.perform(.section(s)) }
                        .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                }
                Divider()
                Button("Find…") { nav.perform(.focusSearch) }
                    .keyboardShortcut("f", modifiers: .command)
                Button("Filter List") { nav.perform(.filterList) }
                    .keyboardShortcut("k", modifiers: .command)
                Button("Refresh") { nav.perform(.refresh) }
                    .keyboardShortcut("r", modifiers: .command)
                Divider()
                Button("Return to Player") { nav.perform(.resumePlayer) }
                    .keyboardShortcut("p", modifiers: .command)
                    .disabled(player?.item == nil)
            }
        }
    }
}

/// The window's minimum width, as a constraint on its content view. Not `.frame(minWidth:)`: SwiftUI hands that to the
/// sidebar's detail column, which then can't narrow while the sidebar slides in, and the toolbar overflows (») for a
/// moment. Not `contentMinSize` either: SwiftUI resets it.
private struct WindowMinimumWidth: NSViewRepresentable {
    let width: CGFloat

    func makeNSView(context: Context) -> Host { Host(width: width) }
    func updateNSView(_ view: Host, context: Context) {}

    final class Host: NSView {
        let width: CGFloat
        private var constraint: NSLayoutConstraint?
        init(width: CGFloat) { self.width = width; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            constraint?.isActive = false
            constraint = window?.contentView?.widthAnchor.constraint(greaterThanOrEqualToConstant: width)
            constraint?.isActive = true
        }
    }
}

// The sidebar layout probe captures the contents of the window. Keep it opt-in and out of releases.
#if DEBUG
let sidebarProbeEnabled = ProcessInfo.processInfo.environment["PROBE"] != nil

@MainActor func probeShots(_ nav: Navigator) async {
    try? await Task.sleep(for: .seconds(3))
    guard let w = NSApp.windows.first(where: { $0.canBecomeMain }), let frame = w.contentView?.superview else { return }
    w.makeKeyAndOrderFront(nil); NSApp.activate()
    func shot(_ name: String) {
        let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)!
        frame.cacheDisplay(in: frame.bounds, to: rep)
        print("PROBEIMG \(name) \(rep.representation(using: .png, properties: [:])!.base64EncodedString())")
    }
    func split(_ v: NSView) -> NSSplitView? {
        if let s = v as? NSSplitView, s.delegate is NSSplitViewController { return s }
        for c in v.subviews { if let s = split(c) { return s } }
        return nil
    }
    func rows(_ tag: String) {
        func walk(_ v: NSView) {
            if let t = v as? NSTableView, t.numberOfRows > 0, "\(type(of: t))".contains("Outline") {
                let r = t.convert(t.rect(ofRow: 0), to: nil)
                print("PROBE \(tag) sidebar row0 top", frame.bounds.height - r.maxY)
            }
            v.subviews.forEach(walk)
        }
        walk(frame)
        print("PROBE \(tag) system toggle hidden:", w.toolbar?.items.map { "\($0.itemIdentifier.rawValue.suffix(14))=\($0.isHidden)" } ?? [])
    }
    let t = w.toolbar?.items.first { $0.itemIdentifier.rawValue.hasSuffix(".toggleSidebar") }
    print("PROBE t0 hidden", t?.isHidden as Any, "view", t?.view as Any)
    try? await Task.sleep(for: .seconds(1))
    let t2 = w.toolbar?.items.first { $0.itemIdentifier.rawValue.hasSuffix(".toggleSidebar") }
    print("PROBE t1 hidden", t2?.isHidden as Any, "same", t === t2)
    func buttons(_ v: NSView) { if "\(type(of: v))".contains("Button") || v is NSButton { print("PROBE btn", type(of: v), v.convert(v.bounds, to: nil)) }; v.subviews.forEach(buttons) }
    buttons(frame)
    guard let item = (split(frame)?.delegate as? NSSplitViewController)?.splitViewItems.first else { print("PROBE no split"); return }
    item.isCollapsed = false
    try? await Task.sleep(for: .seconds(1)); shot("open"); rows("window")
    (split(frame)?.delegate as? NSSplitViewController)?.toggleSidebar(nil)
    try? await Task.sleep(for: .seconds(1)); print("PROBE after toggle collapsed:", item.isCollapsed); shot("collapsed")
    item.isCollapsed = true
    w.toggleFullScreen(nil)
    try? await Task.sleep(for: .seconds(3)); shot("fs-collapsed")
    item.isCollapsed = false
    try? await Task.sleep(for: .seconds(1)); shot("fs-open"); rows("fullscreen")
    w.toggleFullScreen(nil)
    try? await Task.sleep(for: .seconds(3))
    NSApp.terminate(nil)
}
#endif

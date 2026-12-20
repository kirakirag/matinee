import AppKit
import MatineeKit
import SwiftUI

struct RootView: View {
    let store: Result<Store, any Error>
    let feed: FeedModel?
    let search: SearchModel?
    let historyDearrow: DeArrowService?
    let listWorker: WorkerClient
    let forYou: ForYouModel?
    /// Settings' Recommendations: For You is in the sidebar only while it's on.
    @AppStorage("recommendations") private var recommendations = true
    @Environment(Navigator.self) private var nav
    @Environment(PlaybackController.self) private var player: PlaybackController?
    @Environment(DownloadManager.self) private var downloads: DownloadManager?

    var body: some View {
        @Bindable var nav = nav
        // TabView keeps each tab's state with only the visible tab in the window: hidden tabs can't
        // hold keyboard focus, and nothing is rebuilt on a switch.
        TabView(selection: $nav.section) {
            ForEach(AppSection.allCases.filter { $0 != .forYou || recommendations }, id: \.self) { s in
                Tab(value: s) {
                    SectionStack(section: s, root: { tab(s) }, page: { destination($0, in: s) })
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .safeAreaInset(edge: .top, spacing: 0) { NowPlayingBanner() }
                        .modifier(UnderTitleBar())
                } label: {
                    Label { Text(s.title) } icon: { Image(nsImage: sidebarIcons[s]!) }
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .modifier(SidebarButton())   // under the player
        // Always in the window (PlayerView hides itself when dismissed); this body reads nothing from the player.
        .overlay { if let player { PlayerView(player: player) } }
        .overlay(alignment: .bottom) { NoticeView() }
        // An empty, see-through toolbar: the sidebar runs to the top of the window, under the window buttons. Hiding
        // the toolbar would hide those buttons too.
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .modifier(PlayerToolbar())
        .tabViewSidebarBottomBar { DownloadsIndicator() }
        .onAppear { nav.installKeyMonitor() }
        .onChange(of: recommendations) { _, on in if !on, nav.section == .forYou { nav.section = .subscriptions } }
    }

    @ViewBuilder private func destination(_ route: Route, in section: AppSection) -> some View {
        switch route {
        case .channel(let ref, let name):
            if case .success(let store) = store, let historyDearrow {
                ChannelView(section: section, store: store, worker: listWorker, dearrow: historyDearrow, ref: ref, name: name)
            }
        case .playlist(let id, let title):
            if case .success(let store) = store, let historyDearrow {
                PlaylistView(section: section, store: store, worker: listWorker, dearrow: historyDearrow, id: id, title: title)
            }
        }
    }

    @ViewBuilder private func tab(_ section: AppSection) -> some View {
        switch (section, store) {
        case (.history, .success(let store)):
            if let historyDearrow { HistoryView(store: store, dearrow: historyDearrow) }
        case (.history, .failure(let error)):
            ContentUnavailableView("Can't open the database", systemImage: "exclamationmark.triangle",
                                   description: Text(error.localizedDescription))
        case (.search, .success):
            if let search { SearchView(model: search) }
        case (.subscriptions, .success):
            if let feed { FeedView(model: feed) }
        case (.playlists, .success(let store)):
            PlaylistsSection(store: store)
        case (.forYou, .success):
            if let forYou { ForYouView(model: forYou) }
        case (.downloads, .success):
            if let downloads, let historyDearrow { DownloadsView(manager: downloads, dearrow: historyDearrow) }
        case (.settings, _):
            SettingsView(store: try? store.get())
        default:
            ContentUnavailableView(section.title, systemImage: section.symbol,
                                   description: Text("Coming in a later build"))
        }
    }
}

/// In fullscreen with the player up, hides the window toolbar. A modifier, so RootView's body doesn't read the player.
private struct PlayerToolbar: ViewModifier {
    @Environment(PlaybackController.self) private var player: PlaybackController?

    func body(content: Content) -> some View {
        content
            .toolbarVisibility(player?.isPresented == true && player?.isFullscreen == true ? .hidden : .automatic,
                               for: .windowToolbar)
    }
}

extension EnvironmentValues {
    /// How far the window buttons and the sidebar button reach over the content's top-left: none beside the sidebar,
    /// their whole width with it collapsed. Whatever sits in the top-left starts after them.
    @Entry var titleBarLeading: CGFloat = 0
    /// The title bar row's height, for a control lined up with the window buttons.
    @Entry var titleBarHeight: CGFloat = 0
    /// Where the sidebar button is, from the window's top-left.
    @Entry fileprivate var sidebarButtonFrame = CGRect.zero
}

/// Matinee's own sidebar button, beside the window buttons, where the system put its own. The system's is hidden: in
/// fullscreen it slid right whenever the window buttons appeared.
private struct SidebarButton: ViewModifier {
    /// Zero until the window buttons are measured.
    @State private var frame = CGRect.zero
    @State private var toggle: () -> Void = {}

    func body(content: Content) -> some View {
        content
            .environment(\.sidebarButtonFrame, frame)
            .overlay(alignment: .topLeading) {
                if frame != .zero {
                    Button { toggle() } label: { Image(systemName: "sidebar.left") }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .controlSize(.large)
                        .frame(width: frame.width, height: frame.height)
                        .accessibilityLabel("Toggle Sidebar")
                        .help("Hide or Show the Sidebar (B)")
                        #if DEBUG
                        .background { if sidebarProbeEnabled { Color.red.opacity(0.5) } }
                        #endif
                        .offset(x: frame.minX, y: frame.minY)
                        .ignoresSafeArea()
                }
            }
            .background(SystemSidebarButton { zoom, toggleSidebar in
                frame = CGRect(x: zoom.maxX + 17, y: zoom.midY - 18, width: 36, height: 36)   // the system's spot
                toggle = toggleSidebar
            })
    }
}

/// Hides the system sidebar button (`.toolbar(removing: .sidebarToggle)` leaves the sidebar TabView's in place).
/// Reports the zoom button's frame from the top-left of the window holding it (in fullscreen, the toolbar's own), and
/// a toggle that goes straight to the sidebar's split view controller.
private struct SystemSidebarButton: NSViewRepresentable {
    let report: (CGRect, @escaping () -> Void) -> Void

    func makeNSView(context: Context) -> Host { Host(report: report) }
    func updateNSView(_ view: Host, context: Context) { view.hideSidebarToggle() }

    final class Host: NSView {
        let report: (CGRect, @escaping () -> Void) -> Void
        private var observer: NSObjectProtocol?
        init(report: @escaping (CGRect, @escaping () -> Void) -> Void) { self.report = report; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }

        isolated deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard window != nil else { return }
            // SwiftUI adds the toolbar's items after the window, and again when it rebuilds the toolbar.
            observer = NotificationCenter.default.addObserver(forName: NSToolbar.willAddItemNotification,
                                                              object: nil, queue: .main) { [weak self] note in
                guard let toolbar = note.object as? NSToolbar,
                      let item = note.userInfo?["item"] as? NSToolbarItem else { return }
                MainActor.assumeIsolated {
                    guard toolbar === self?.window?.toolbar else { return }
                    Self.hideIfSidebarToggle(item)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window else { return }
                hideSidebarToggle()
                guard let zoom = window.standardWindowButton(.zoomButton),
                      let height = zoom.window?.contentView?.bounds.height else { return }
                let r = zoom.convert(zoom.bounds, to: nil)
                report(CGRect(x: r.minX, y: height - r.maxY, width: r.width, height: r.height)) { [weak window] in
                    guard let content = window?.contentView else { return }
                    (Self.splitView(in: content)?.delegate as? NSSplitViewController)?.toggleSidebar(nil)
                }
            }
        }
        override func layout() {
            super.layout()
            hideSidebarToggle()
        }
        func hideSidebarToggle() {
            #if DEBUG
            if sidebarProbeEnabled { print("PROBE hide", window?.toolbar?.items.map(\.itemIdentifier.rawValue) as Any) }
            #endif
            window?.toolbar?.items.forEach(Self.hideIfSidebarToggle)
        }

        private static func hideIfSidebarToggle(_ item: NSToolbarItem) {
            guard !item.isHidden, item.itemIdentifier.rawValue.hasSuffix(".toggleSidebar") else { return }
            item.isHidden = true
            #if DEBUG
            if sidebarProbeEnabled { print("PROBE hid", ObjectIdentifier(item)) }
            #endif
        }
        private static func splitView(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView, split.delegate is NSSplitViewController { return split }
            return view.subviews.lazy.compactMap(splitView).first
        }
    }
}

/// Runs the content up into the hidden title bar, and tells it how far the buttons there reach over it.
private struct UnderTitleBar: ViewModifier {
    @Environment(\.sidebarButtonFrame) private var button
    @State private var minX: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(\.titleBarLeading, button == .zero ? 0 : max(0, button.maxX + 4 - minX))
            .environment(\.titleBarHeight, button.midY * 2)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { minX = $0 }
            .ignoresSafeArea(.container, edges: .top)
    }
}

/// Navigator's transient notice. Its own view, so a notice doesn't re-evaluate RootView's body.
private struct NoticeView: View {
    @Environment(Navigator.self) private var nav

    var body: some View {
        if let notice = nav.notice {
            Text(notice)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: .capsule)
                .padding(.bottom, 24)
                .allowsHitTesting(false)
        }
    }
}

/// One section's pages over its main view. Not NavigationStack: inside the sidebar TabView, macOS hosts every
/// section's stack in one shared split view, and they mixed up (a page pushed in one section showed in another, or
/// never). Covered views stay loaded, like NavigationStack's, so going back keeps results, selection and scrolling.
private struct SectionStack<Root: View, Page: View>: View {
    let section: AppSection
    @ViewBuilder let root: () -> Root
    @ViewBuilder let page: (Route) -> Page
    @Environment(Navigator.self) private var nav
    @Environment(\.titleBarLeading) private var titleBarLeading
    @Environment(\.titleBarHeight) private var titleBarHeight
    /// The first responder before each push, given back when that page is popped (covered views don't reappear).
    @State private var responders: [WeakResponder] = []

    var body: some View {
        let path = nav.paths[section] ?? []
        ZStack {
            covered(root(), visible: path.isEmpty)
            ForEach(Array(path.enumerated()), id: \.offset) { i, route in
                covered(VStack(alignment: .leading, spacing: 0) {
                    Button { nav.pop() } label: { Label("Back", systemImage: "chevron.left") }
                        .buttonStyle(.borderless)
                        .help("Back (Esc)")
                        .padding(.horizontal, 10)
                        .padding(.leading, titleBarLeading)
                        .frame(minHeight: titleBarHeight)   // in line with the window buttons
                    page(route)
                }
                .background(.background), visible: i == path.count - 1)
                .id(route)   // another route at the same depth is a new page
            }
        }
        .onChange(of: path.count) { old, new in
            if new > old {
                responders.append(WeakResponder(NSApp.keyWindow?.firstResponder))
            } else {
                let restore = responders.count > new ? responders[new].value : nil
                responders.removeLast(max(0, responders.count - new))
                if let view = restore as? NSView { DispatchQueue.main.async { view.window?.makeFirstResponder(view) } }
            }
        }
    }

    private func covered(_ view: some View, visible: Bool) -> some View {
        // Disabled too: a covered view's single-key shortcuts (a channel page's D) must not fire from underneath.
        view.opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible).disabled(!visible)
    }
}

private struct WeakResponder {
    weak var value: NSResponder?
    init(_ value: NSResponder?) { self.value = value }
}

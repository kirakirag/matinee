#if DEBUG
import Foundation
import MatineeKit

/// Launch arguments used only for automated simulator verification in Debug builds.
@MainActor enum DebugHooks {
    static func runIfRequested(app: AppState) {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "debugSettings") {
            app.showSettings = true
        }
        if let tab = defaults.string(forKey: "debugTab") {
            switch tab {
            case "subscriptions": app.selectedTab = .subscriptions
            case "forYou": app.selectedTab = .forYou
            case "history": app.selectedTab = .history
            case "downloads": app.selectedTab = .downloads
            case "search": app.selectedTab = .search
            default: break
            }
        }
        if let query = defaults.string(forKey: "debugSearch"), !query.isEmpty {
            app.selectedTab = .search
            app.search.query = query
            app.search.search()
        }
        if let channel = defaults.string(forKey: "debugChannel"), let ref = ChannelRef.parse(channel) {
            app.openChannel(ref, name: defaults.string(forKey: "debugChannelName"))
        }
        if let playlist = defaults.string(forKey: "debugPlaylist"), PlaylistID.isValid(playlist) {
            app.selectedTab = .subscriptions
            app.subscriptionsPath.append(.playlist(playlist, title: nil))
        }
        if let videoId = defaults.string(forKey: "debugDownload"), VideoID.isValid(videoId) {
            let height = defaults.integer(forKey: "debugDownloadHeight")
            app.downloads.save(videoId: videoId, title: "", channelName: "", channelId: nil, lengthSeconds: nil,
                               maxHeight: height > 0 ? height : nil)
            app.selectedTab = .downloads
        }
        if let videoId = defaults.string(forKey: "debugPlay"), VideoID.isValid(videoId) {
            let start = defaults.string(forKey: "debugStart").flatMap(Double.init)
            app.player.open(.init(
                videoId: videoId,
                title: "",
                channelName: "",
                channelId: nil,
                lengthSeconds: nil,
                publishedAt: nil,
                startAt: start
            ))
        }
    }
}
/// Testing only: with `MATINEE_DEBUG_PROXY=<port>`, AVPlayer (which has no proxy setting) loads HLS through the
/// loopback relay's `/hls?u=` endpoint, which rewrites playlist URIs to come back through it.
enum DebugRelay {
    /// `-debugProxy <port>` sets `MATINEE_DEBUG_PROXY`, and `HTTPS_PROXY` for the embedded worker, before anything
    /// reads them, so a test can launch with plain `xcrun simctl launch … -debugProxy 8899`.
    static func adoptLaunchArgument() {
        guard let port = UserDefaults.standard.string(forKey: "debugProxy"), UInt16(port) != nil else { return }
        setenv("MATINEE_DEBUG_PROXY", port, 1)
        setenv("HTTPS_PROXY", "http://127.0.0.1:\(port)", 1)
    }

    static func wrap(_ url: URL) -> URL {
        guard let port = ProcessInfo.processInfo.environment["MATINEE_DEBUG_PROXY"], UInt16(port) != nil,
              var parts = URLComponents(string: "http://127.0.0.1:\(port)/hls") else { return url }
        parts.queryItems = [URLQueryItem(name: "u", value: url.absoluteString)]
        return parts.url ?? url
    }
}
#endif

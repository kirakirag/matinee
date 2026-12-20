import MatineeKit
import MLX
import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    private let events = BackgroundDownloadEvents()
    private var startup: Task<AppState, Error>?

    /// A background relaunch and a foreground scene may both request the same session.
    func loadAppState() async throws -> AppState {
        if let startup { return try await startup.value }
        let task = Task { try await AppState.make(backgroundEvents: events) }
        startup = task
        return try await task.value
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DownloadManager.sessionIdentifier else { return completionHandler() }
        events.register(completionHandler)
        Task {
            do { _ = try await loadAppState() }
            catch { events.finish() }
        }
    }
}

@main
struct MatineeiOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState: AppState?
    @State private var startupError: String?
    @Environment(\.scenePhase) private var scenePhase

    #if DEBUG
    init() { DebugRelay.adoptLaunchArgument() }
    #endif

    var body: some Scene {
        WindowGroup {
            Group {
                if let app = appState {
                    RootTabView(app: app)
                        .environment(app)
                } else if let startupError {
                    ContentUnavailableView(
                        "Couldn't open database",
                        systemImage: "exclamationmark.triangle",
                        description: Text(startupError)
                    )
                } else {
                    ProgressView()
                }
            }
            .modifier(SyncFileHandler(sync: appState?.sync))
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .onChange(of: scenePhase) {
                if scenePhase == .active {   // resume after backgrounding
                    appState?.localModels.downloadIfWanted()
                    appState?.sync.resume()
                }
            }
            .task {
                #if DEBUG
                MLXSelfTest.runIfRequested()
                await ModelSelfTest.runIfRequested()
                #endif
                await WorkerSelfTest.runIfRequested()
                if appState == nil && startupError == nil {
                    do {
                        let state = try await appDelegate.loadAppState()
                        appState = state
                        state.warmUp()
                        state.localModels.downloadIfWanted()   // background; waits for Wi-Fi unless cellular is on
                        #if DEBUG
                        DebugHooks.runIfRequested(app: state)
                        #endif
                    } catch {
                        startupError = error.localizedDescription
                    }
                }
            }
        }
    }
}

private struct RootTabView: View {
    @Bindable var app: AppState

    var body: some View {
        TabView(selection: $app.selectedTab) {
            Tab("Subscriptions", systemImage: "play.square.stack", value: .subscriptions) {
                SubscriptionsView(
                    model: app.feed,
                    subscriptions: app.subscriptions,
                    path: $app.subscriptionsPath,
                    onOpenVideo: { row in
                        app.player.open(.init(
                            videoId: row.video.videoId,
                            title: row.video.title,
                            channelName: row.video.channelName,
                            channelId: row.video.channelId,
                            lengthSeconds: nil,
                            publishedAt: row.video.publishedAt,
                            displayTitle: row.title,
                            thumbnailURL: row.thumbnail
                        ))
                    },
                    onOpenSettings: { app.showSettings = true }
                )
            }

            Tab("For You", systemImage: "sparkles", value: .forYou) {
                ForYouView(
                    model: app.forYou,
                    path: $app.forYouPath,
                    onOpenSettings: { app.showSettings = true }
                )
            }

            Tab("History", systemImage: "clock", value: .history) {
                HistoryView(
                    model: app.history,
                    path: $app.historyPath,
                    onOpenVideo: { item in
                        let e = item.entry
                        app.player.open(.init(
                            videoId: e.videoId,
                            title: e.title,
                            channelName: e.channelName,
                            channelId: e.channelId,
                            lengthSeconds: e.lengthSeconds,
                            publishedAt: e.publishedAt,
                            displayTitle: item.title,
                            thumbnailURL: item.thumbnail
                        ))
                    },
                    onOpenSettings: { app.showSettings = true }
                )
            }

            Tab("Downloads", systemImage: "arrow.down.circle", value: .downloads) {
                DownloadsView(
                    manager: app.downloads,
                    path: $app.downloadsPath,
                    onOpenSettings: { app.showSettings = true }
                )
            }
            .badge(app.downloads.activeCount)

            Tab("Search", systemImage: "magnifyingglass", value: .search, role: .search) {
                SearchView(
                    model: app.search,
                    path: $app.searchPath,
                    onOpenSettings: { app.showSettings = true }
                )
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .fullScreenCover(isPresented: Binding(
            get: { app.player.isPresented },
            set: { if !$0 && !app.player.isPiPActive && !app.player.isStartingPiP { app.player.close() } }
        )) {
            PlayerView(controller: app.player)
                .modifier(SyncFileAlerts())
        }
        .sheet(isPresented: $app.showSettings) {
            SettingsView {
                app.rebuildForSettings()
            }
            .modifier(SyncFileAlerts())
        }
        .alert("Error", isPresented: Binding(
            get: { app.errorNotice != nil },
            set: { if !$0 { app.errorNotice = nil } }
        )) {
            Button("OK", role: .cancel) { app.errorNotice = nil }
        } message: {
            Text(app.errorNotice ?? "")
        }
    }
}

#if DEBUG
import os

/// `-mlxtest YES`: checks whether MLX executes on the current runtime (iOS Simulator vs device) and exits.
enum MLXSelfTest {
    static func runIfRequested() {
        guard UserDefaults.standard.bool(forKey: "mlxtest") else { return }
        #if targetEnvironment(simulator)
        let availMB = os_proc_available_memory() / (1 << 20)
        print("mlxtest simulator=true supported=false availMB=\(availMB) reason=mlx::core::metal::Device::Device() aborts in iOS Simulator")
        #else
        let dev = Device.defaultDevice()
        let info = GPU.deviceInfo()
        let a = MLXArray([1.0, 2.0, 3.0, 4.0] as [Float])
        let b = a * 2.0 + 1.0
        eval(b)
        let availMB = os_proc_available_memory() / (1 << 20)
        print("mlxtest simulator=false device=\(dev) maxRecommendedMB=\(info.maxRecommendedWorkingSetSize / (1 << 20)) memMB=\(info.memorySize / (1 << 20)) availMB=\(availMB) result=\(b.asArray(Float.self))")
        #endif
        fflush(stdout)
        exit(0)
    }
}
#endif

/// `-workerselftest <video id>`: resolves the video's HLS stream and runs a search through the embedded worker,
/// printing the replies and timings, then exits. `-workerselftest offline` checks the packaged runtime alone.
enum WorkerSelfTest {
    static func runIfRequested() async {
        guard let id = UserDefaults.standard.string(forKey: "workerselftest") else { return }
        let worker = EmbeddedWorker.client(parallel: 2, timeout: .seconds(120))
        let clock = ContinuousClock()
        var start = clock.now
        let ready = await worker.warmUp()
        print("selftest warm \(clock.now - start) ready=\(ready)")
        if id == "offline" {
            await worker.shutdown()
            fflush(stdout)
            exit(ready ? 0 : 1)
        }
        start = clock.now
        do {
            let clients = UserDefaults.standard.string(forKey: "workerselftestClients")?.split(separator: ",").map(String.init)
            let hls = try await worker.hls(id, clients: clients)
            print("selftest hls \(clock.now - start) hls=\(hls.hlsURL != nil) qualities=\(hls.qualities) jsc=\(hls.jsc ?? "-") subs=\(hls.subtitles.count)")
        } catch {
            print("selftest hls failed: \(error)")
        }
        start = clock.now
        do {
            let page = try await worker.list(.search("lofi hip hop", SearchFilter()), first: 5)
            print("selftest search \(clock.now - start) \(page.entries.map(\.title))")
        } catch {
            print("selftest search failed: \(error)")
        }
        exit(0)
    }
}

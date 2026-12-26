import Foundation
import Synchronization
import Testing
@testable import MatineeKit

private let video = "testVideo01"

struct BackgroundPauseTests {
    private let suite = "BackgroundPauseTests.\(UUID().uuidString)"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    @Test func lastsTwelveHoursAndSurvivesARelaunch() {
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_000_000)
        #expect(!BackgroundPause(defaults: defaults).isActive)
        BackgroundPause(defaults: defaults, now: { start }).begin()
        #expect(BackgroundPause(defaults: defaults, now: { start.addingTimeInterval(12 * 3600 - 1) }).isActive)
        #expect(!BackgroundPause(defaults: defaults, now: { start.addingTimeInterval(12 * 3600) }).isActive)
    }

    /// The bot check as an open's error, and as a description batch that YouTube cut short.
    @Test(arguments: [#""ok":false,"error":"ERROR: [youtube] Sign in to confirm you’re not a bot.""#,
                      #""ok":true,"descriptions":{},"stopped":true"#])
    func aBotCheckStopsOnlyBackgroundLookups(reply: String) async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let pipes = WorkerPipes(), pause = BackgroundPause(defaults: defaults)
        let client = WorkerClient(connect: { pipes.connection }, parallel: 2, pause: pause)
        let first = Task { try await client.descriptions(of: [video]) }
        let request = try await pipes.next()
        #expect(!pause.isActive)
        try pipes.send(#"{"rid":\#(request.rid),\#(reply)}"#)
        _ = await first.result
        #expect(pause.isActive)

        await #expect(throws: WorkerError.self) { try await client.related(of: video) }
        await #expect(throws: WorkerError.self) { try await client.playlists(of: video) }
        #expect(try await client.descriptions(of: [video]).isEmpty)
        #expect(!pipes.hasRequest, "background lookups stay on the Mac")

        let open = Task { try await client.hls(video) }
        #expect(try await pipes.next().op == "hls", "a video the user opens is still tried")
        await client.shutdown()
        _ = await open.result
    }

    @Test func anOrdinaryFailureDoesNotPause() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let pipes = WorkerPipes(), pause = BackgroundPause(defaults: defaults)
        let client = WorkerClient(connect: { pipes.connection }, pause: pause)
        let open = Task { try await client.hls(video) }
        try pipes.send(#"{"rid":\#(try await pipes.next().rid),"ok":false,"error":"Video unavailable"}"#)
        _ = await open.result
        #expect(!pause.isActive)
        await client.shutdown()
    }

    @Test func theResolverPrefetchesNothingWhilePaused() async throws {
        let calls = Mutex<[String]>([]), paused = Mutex(true)
        let resolver = PlaybackResolver(resolve: { id, _, _ in
            calls.withLock { $0.append(id) }
            throw WorkerError.crashed
        }, isPaused: { paused.withLock { $0 } })
        await resolver.prefetch("a")
        _ = try? await resolver.resolve("b")
        #expect(calls.withLock { Set($0) } == ["b"])
    }
}

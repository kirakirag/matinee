#if os(macOS) || os(iOS)
import Foundation
import MatineeKit
import Testing

@MainActor private final class TestPlaylistPlayer: PlaylistPlayer {
    var ids: [String] = []
    var token = 0
    static func playlistItem(_ row: PlaylistRow) -> String { row.id }
    func open(_ items: [String], start: Int, title: String?) -> Int {
        ids = items
        token += 1
        return token
    }
    func appendToQueue(_ items: [String], token: Int) {
        if isCurrentQueue(token) { ids += items }
    }
    func isCurrentQueue(_ token: Int) -> Bool { self.token == token }
    func adoptQueue(_ items: [String], at index: Int, title: String, token: Int) -> Int? {
        guard isCurrentQueue(token) else { return nil }
        return open(items, start: index, title: title)
    }
}

@MainActor struct PlaylistLoaderTests {
    private let store: Store
    private let pipes: WorkerPipes
    private let worker: WorkerClient
    private let player = TestPlaylistPlayer()
    private let model: PlaylistLoader<TestPlaylistPlayer>

    init() throws {
        let pipes = WorkerPipes()
        self.pipes = pipes
        store = try Store.inMemory()
        worker = WorkerClient(connect: { pipes.connection }, firstTimeout: .seconds(3), parallel: 2)
        model = PlaylistLoader(store: store, worker: worker,
                               dearrow: DeArrowService(store: store) { _ in Data("{}".utf8) },
                               id: "PLaaaaaaaaaa", title: nil)
    }

    private func sendPage(_ request: WorkerPipes.Request, _ ids: [String], done: Bool = false) throws {
        let entries = ids.map { #"{"kind":"video","id":"\#($0)"}"# }.joined(separator: ",")
        try pipes.send(#"{"rid":\#(request.rid),"ok":true,"title":"Mix","entries":[\#(entries)],"cursor":1,"done":\#(done)}"#)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    @Test func refreshReplacesRowsWithoutDuplicatingTheQueue() async throws {
        model.load()
        try sendPage(await pipes.next(), ["aaaaaaaaaaa"])
        let stale = try await pipes.next()
        model.play(from: "aaaaaaaaaaa", in: player)
        let refresh = Task { await model.refresh() }
        let fresh = try await pipes.next()
        #expect(fresh.op == "list")
        try sendPage(stale, ["ccccccccccc"], done: true)
        try sendPage(fresh, ["aaaaaaaaaaa"])
        let more = try await pipes.next()
        #expect(more.op == "more" && model.isLoading)
        model.cancel() // the current queue still needs the rest
        try sendPage(more, ["aaaaaaaaaaa", "bbbbbbbbbbb"], done: true)
        await refresh.value
        #expect(model.finished && !model.isLoading)
        #expect(player.ids == ["aaaaaaaaaaa", "bbbbbbbbbbb"])
        #expect(model.rows.map(\.id) == player.ids)
        #expect(try store.recentPlaylists().first?.videoCount == 2)
        await worker.shutdown()
    }

    @Test func pauseRetainsConsumedPageAndLateCountRespectsDeletion() async throws {
        model.load()
        try sendPage(await pipes.next(), ["aaaaaaaaaaa"])
        let consumed = try await pipes.next()
        model.cancel()
        try sendPage(consumed, ["bbbbbbbbbbb"])
        try await waitFor { model.rows.count == 2 }
        #expect(!model.isLoading && !pipes.hasRequest)
        try store.removePlaylist(id: model.id)
        model.load()
        let more = try await pipes.next()
        #expect(more.op == "more")
        try sendPage(more, ["ccccccccccc"], done: true)
        try await waitFor { !model.isLoading }
        #expect(model.rows.map(\.id) == ["aaaaaaaaaaa", "bbbbbbbbbbb", "ccccccccccc"])
        #expect(try store.recentPlaylists().isEmpty)
        await worker.shutdown()
    }

    @Test func attachingToAnExistingVideoKeepsRecentsUnchanged() async throws {
        model.attach(videoId: "bbbbbbbbbbb", player: player, token: player.token)
        try sendPage(await pipes.next(), ["aaaaaaaaaaa"])
        try sendPage(await pipes.next(), ["bbbbbbbbbbb"], done: true)
        try await waitFor { !model.isLoading }
        #expect(player.ids == ["aaaaaaaaaaa", "bbbbbbbbbbb"])
        #expect(try store.recentPlaylists().isEmpty)
        await worker.shutdown()
    }
}
#endif

import Foundation
import MatineeKit
import Testing

@Test func stalePlaybackCannotUndoADeletionOrRewindANewerWatch() throws {
    let store = try Store.inMemory()
    let old = HistoryEntry.sample(i: 1)
    var latest = old
    latest.watchedAt = old.watchedAt.addingTimeInterval(10)
    latest.positionSeconds = 43
    try store.recordPlayback(latest)
    try store.recordPlayback(old)
    #expect(try store.history() == [latest])
    try store.deleteHistory(videoId: old.id)
    try store.recordPlayback(old)
    #expect(try store.history().isEmpty)
    #expect(try store.tombstones().count == 1)
    try store.upsert([latest])
    try store.recordPlayback(old)
    #expect(try store.history() == [latest])
}

#if os(macOS) || os(iOS)
@MainActor struct HistoryModelTests {
    @Test func refreshOverlappingAnEditReturnsTheCommittedRows() async throws {
        let writes = StoreWrites()
        let store = try Store.inMemory()
        let entry = HistoryEntry.sample(i: 1)
        let (started, report) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let read = Task {
            try await writes.read {
                let entries = try store.history()
                if entries.isEmpty {
                    report.yield()
                    guard release.wait(timeout: .now() + 3) == .success else { throw WorkerError.timedOut }
                }
                return entries
            }
        }
        for await _ in started { break }
        report.finish()
        writes.submit({ try store.recordPlayback(entry) }) { _ in }
        release.signal()
        #expect(try await read.value == [entry])
    }

    @Test(arguments: [false, true])
    func deleteAndUndoInSuccessionPreservesDatesAndOrder(stack: Bool) async throws {
        let store = try Store.inMemory()
        let first = HistoryEntry.sample(i: 2), second = HistoryEntry.sample(i: 1)
        try store.upsert([first, second])
        let model = HistoryModel(store: store, dearrow: DeArrowService(store: store) { _ in Data("{}".utf8) },
                                 keepUndoStack: stack)
        await model.reload()
        model.remove(try #require(model.shown.first))
        model.remove(try #require(model.shown.first))
        #expect(model.shown.isEmpty)
        #expect(model.undoRemove() == second)
        #expect(model.undoRemove() == (stack ? first : nil))
        await model.reload()
        let expected = stack ? [first, second] : [second]
        #expect(model.shown.map(\.entry) == expected)
        #expect(try store.history() == expected)
        #expect(try store.tombstones().count == (stack ? 0 : 1))
        #expect(model.recentlyRemoved == nil)
    }

    @Test func immediateReopenSeesTheLatestPosition() async throws {
        let store = try Store.inMemory()
        let model = HistoryModel(store: store, dearrow: DeArrowService(store: store) { _ in Data("{}".utf8) })
        var entry = HistoryEntry.sample(i: 1)
        for i in 1...20 {
            entry.positionSeconds = Double(i)
            model.record(entry)
        }
        #expect(await model.entry(for: entry.id) == entry)
        await model.reload()
        #expect(model.shown.first?.entry == entry)
        model.query = "not in title"
        #expect(model.shown.isEmpty)
        model.query = "Video"
        #expect(model.shown.count == 1)
    }
}
#endif

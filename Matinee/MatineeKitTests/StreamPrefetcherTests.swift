import Foundation
@testable import MatineeKit
import Testing

struct StreamPrefetcherTests {
    private let first = "aaaaaaaaaaa"
    private let next = "bbbbbbbbbbb"
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let saves = DispatchQueue(label: "HLSStreamCacheTests")

    private func cleanUp() {
        saves.sync {}
        try? FileManager.default.removeItem(at: directory)
    }

    private func respond(_ request: WorkerPipes.Request, on pipes: WorkerPipes) throws {
        try pipes.send(#"{"rid":\#(request.rid),"ok":true,"hls_url":"https://example.invalid/list","expire":4102444800}"#)
    }

    @Test func aTapJoinsAnActiveResolveButBypassesSpeculativePacing() async throws {
        defer { cleanUp() }
        let cache = HLSStreamCache(directory: directory, saveQueue: saves)
        let pipes = WorkerPipes()
        let worker = WorkerClient(connect: { pipes.connection }, parallel: 2)
        let prefetcher = StreamPrefetcher(worker: worker, cache: cache, hasLocalCopy: { _ in false },
                                          minSpacing: .seconds(60))
        await prefetcher.prefetch(first)
        let start = try await pipes.next()
        #expect(start.id == first)
        let joined = Task { try await prefetcher.stream(for: first) }
        try respond(start, on: pipes)
        #expect(try await joined.value == cache.get(first))
        await prefetcher.prefetch(next)
        let tap = Task { try await prefetcher.stream(for: next) }
        defer { tap.cancel() }
        // A real tap should reach the worker within the pipe's timeout even with a one-minute pacing delay.
        let second = try await pipes.next()
        #expect(second.id == next)
        try respond(second, on: pipes)
        #expect(try await tap.value == cache.get(next))
        #expect(!pipes.hasRequest)
        await worker.shutdown()
    }

    @Test func downloadedAndCachedStreamsDoNotResolveAgain() async throws {
        defer { cleanUp() }
        let cache = HLSStreamCache(directory: directory, saveQueue: saves)
        let stream = try JSONDecoder().decode(HLSStream.self, from: Data(
            #"{"hls_url":"https://example.invalid/list","expire":4102444800}"#.utf8))
        cache.set(stream, for: next)
        let worker = WorkerClient(connect: {
            Issue.record("Unexpected resolve")
            throw WorkerError.timedOut
        })
        let prefetcher = StreamPrefetcher(worker: worker, cache: cache, hasLocalCopy: { [first] in $0 == first })
        await prefetcher.prefetch(first)
        await prefetcher.prefetch(next)
        #expect(try await prefetcher.stream(for: next) == stream)
        saves.sync {}
        let reloaded = HLSStreamCache(directory: directory, saveQueue: saves)
        reloaded.load()
        #expect(reloaded.get(next) == stream)
        #expect(reloaded.get(next, now: stream.expire.addingTimeInterval(-60)) == nil)
        cache.remove(next)
        saves.sync {}
        let removed = HLSStreamCache(directory: directory, saveQueue: saves)
        removed.load()
        #expect(removed.get(next) == nil)
    }
}

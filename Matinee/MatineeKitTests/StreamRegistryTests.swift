import Foundation
import Synchronization
import Testing
@testable import MatineeKit

private func resolved(video: String = "https://example.com/v?clen=5", audio: String?) -> Resolved {
    var json: [String: Any] = ["video_url": video, "height": 1080, "expire": 100_000, "headers": [:] as [String: String]]
    if let audio { json["audio_url"] = audio }
    return try! JSONDecoder().decode(Resolved.self, from: JSONSerialization.data(withJSONObject: json))
}

struct StreamRegistryTests {
    @Test func opensOnlyTheCurrentLoad() {
        let registry = StreamRegistry()
        let first = registry.register(resolved(audio: "https://example.com/a?clen=7"))
        #expect(registry.open(first.video)?.size() == 5)
        #expect(registry.open(first.audio!)?.size() == 7)
        let second = registry.register(resolved(audio: nil))
        #expect(second.audio == nil)
        #expect(registry.open(first.video) == nil)
        #expect(registry.open(second.video) != nil)
        #expect(registry.open("matinee-yt://a/" + second.video.split(separator: "/").last!) == nil)
    }

    /// mpv can call a stream's cancel callback after its close callback, so a stream must outlive mpv's reference.
    @Test func openedStreamLivesAsLongAsTheRegistry() {
        var registry: StreamRegistry? = StreamRegistry()
        weak var stream: RangedStream?
        do { stream = registry!.open(registry!.register(resolved(audio: nil)).video) }
        _ = registry!.register(resolved(audio: nil))
        #expect(stream != nil)
        registry = nil
        #expect(stream == nil)
    }

    @Test func clearForgetsTheLoadAndItsFailure() {
        let registry = StreamRegistry()
        let first = registry.register(resolved(audio: nil))
        registry.clear()   // a local file is playing: nothing of the old load may open or count as its failure
        #expect(registry.open(first.video) == nil)
        #expect(registry.failure == nil)
    }

    /// mpv may still read the previous video's stream after the next load registered; its failure isn't the new one's.
    @Test func failureOfAnEarlierLoadIsIgnored() async {
        let refusals = Mutex(2)
        let registry = StreamRegistry(fetch: { request in
            guard refusals.withLock({ $0 -= 1; return $0 < 0 }) else { throw RangedStream.BadStatus(code: 403) }
            return try await oneByte(request)
        })
        let old = registry.open(registry.register(resolved(audio: nil)).video)!
        let current = registry.open(registry.register(resolved(audio: nil)).video)!
        #expect(await readByte(old) == -1)
        #expect(registry.failure == nil)
        #expect(await readByte(current) == -1)
        #expect(registry.failure == "HTTP error 403")
        // The next read gets through, so playback goes on and nothing has failed any more.
        #expect(await readByte(current) == 1)
        #expect(registry.failure == nil)
    }

    /// Renews both links of a load whose links are refused, as `fresh`; returns the bytes read, and the resolves it took.
    private func renew(as fresh: Resolved) async -> (video: Int, audio: Int, resolves: Int, failure: String?) {
        let registry = StreamRegistry(fetch: { request in
            guard request.url!.query!.contains("fresh") else { throw RangedStream.BadStatus(code: 403) }
            return try await oneByte(request)
        })
        let resolves = Mutex(0)
        let urls = registry.register(resolved(audio: "https://example.com/a?clen=7")) {
            resolves.withLock { $0 += 1 }
            return fresh
        }
        let video = await readByte(registry.open(urls.video)!)
        let audio = await readByte(registry.open(urls.audio!)!)
        return (video, audio, resolves.withLock { $0 }, registry.failure)
    }

    @Test func videoAndAudioShareOneRenewal() async {
        let r = await renew(as: resolved(video: "https://example.com/v?clen=5&fresh", audio: "https://example.com/a?clen=7&fresh"))
        #expect(r == (1, 1, 1, nil))
    }

    /// Every read of every stream together: mpv reads a failed stream again, and each try would be another resolve.
    @Test func aLoadIsResolvedAgainAtMostThreeTimes() async {
        let registry = StreamRegistry(fetch: { _ in throw RangedStream.BadStatus(code: 403) }), resolves = Mutex(0)
        let urls = registry.register(resolved(audio: "https://example.com/a?clen=7")) {
            let n = resolves.withLock { $0 += 1; return $0 }
            return resolved(video: "https://example.com/v?clen=5&n=\(n)", audio: "https://example.com/a?clen=7&n=\(n)")
        }
        let video = registry.open(urls.video)!, audio = registry.open(urls.audio!)!
        for _ in 0..<3 {
            #expect(await readByte(video) == -1)
            #expect(await readByte(audio) == -1)
        }
        #expect(resolves.withLock { $0 } == 3)
    }

    @Test func renewalToAnotherFileIsRefused() async {
        let r = await renew(as: resolved(video: "https://example.com/v?clen=6&fresh", audio: "https://example.com/a?clen=7&fresh"))
        #expect((r.video, r.audio) == (-1, 1))
        #expect(r.failure == "HTTP error 403")
    }
}

@Sendable private func oneByte(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
    (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
     AsyncThrowingStream { $0.yield(Data([1])); $0.finish() })
}

/// A blocking read, off the cooperative pool as on mpv's threads.
private func readByte(_ s: RangedStream) async -> Int {
    await withCheckedContinuation { c in
        DispatchQueue.global().async {
            var byte: UInt8 = 0
            c.resume(returning: s.read(into: &byte, count: 1))
        }
    }
}

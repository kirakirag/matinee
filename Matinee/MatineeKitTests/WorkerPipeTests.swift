import Foundation
import MatineeKit
import Synchronization
import Testing

/// Real pipes, with the test controlling the worker's replies. Runs in-process on Mac and iOS.
final class WorkerPipes: Sendable {
    struct Request: Decodable {
        let rid: Int
        let op: String
        let id: String?
        let target: Int?
        let container: String?
    }

    let input = Pipe()
    let output = Pipe()
    private let buffer = Mutex(Data())

    init() {
        input.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
            self?.buffer.withLock { $0.append(chunk) }
        }
    }

    var connection: WorkerConnection {
        WorkerConnection(input: input.fileHandleForWriting, output: output.fileHandleForReading, errors: nil) {
            [input, output] in
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForWriting.close()
        }
    }

    var hasRequest: Bool { buffer.withLock { !$0.isEmpty } }

    func next() async throws -> Request {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        repeat {
            let line: Data? = buffer.withLock { data in
                guard let end = data.firstIndex(of: 10) else { return nil }
                defer { data.removeSubrange(...end) }
                return data.prefix(upTo: end)
            }
            if let line { return try JSONDecoder().decode(Request.self, from: line) }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        throw WorkerError.timedOut
    }

    func send(_ line: String) throws {
        try output.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }
}

private extension WorkerClient {
    /// Start on the client's actor and return when the request has suspended for a reply.
    func enqueueHLS(_ id: String) -> Task<HLSStream, Error> {
        Task.immediate { try await self.hls(id) }
    }
}

struct WorkerPipeTests {
    @Test func aFailedWarmupIsReportedAndCanBeRetried() async throws {
        let pipes = WorkerPipes()
        let client = WorkerClient(connect: { pipes.connection }, firstTimeout: .seconds(2))
        let first = Task { await client.warmUp() }
        let failed = try await pipes.next()
        try pipes.send(#"{"rid":\#(failed.rid),"ok":false,"error":"not ready"}"#)
        #expect(await !first.value)
        let retry = Task { await client.warmUp() }
        let successful = try await pipes.next()
        try pipes.send(#"{"rid":\#(successful.rid),"ok":true}"#)
        #expect(await retry.value)
        await client.shutdown()
    }

    @Test func queuedRequestCancelledBeforeSendingNeverReachesWorker() async throws {
        let pipes = WorkerPipes()
        let client = WorkerClient(connect: { pipes.connection }, firstTimeout: .seconds(2))
        let first = await client.enqueueHLS("aaaaaaaaaaa")
        let request = try await pipes.next()
        let second = await client.enqueueHLS("bbbbbbbbbbb")
        second.cancel()
        await #expect(throws: CancellationError.self) { try await second.value }
        try pipes.send(#"{"rid":\#(request.rid),"ok":true,"hls_url":"https://example.invalid/list","expire":100}"#)
        _ = try await first.value
        let third = Task { try await client.resolve("ccccccccccc") }
        let next = try await pipes.next()
        #expect(next.op == "resolve", "the cancelled HLS request never entered the pipe")
        await client.shutdown()
        _ = await third.result
    }

    @Test func cancelledRequestReleasesItsCallerButKeepsItsSlotUntilTheReply() async throws {
        let pipes = WorkerPipes()
        let client = WorkerClient(connect: { pipes.connection }, firstTimeout: .seconds(2))
        let first = Task { try await client.resolve("aaaaaaaaaaa", container: "mp4") }
        let request = try await pipes.next()
        #expect(request.container == "mp4")
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        let second = await client.enqueueHLS("bbbbbbbbbbb")
        #expect(!pipes.hasRequest)
        try pipes.send(#"{"rid":\#(request.rid),"ok":false,"error":"late"}"#)
        let hls = try await pipes.next()
        #expect(hls.op == "hls")
        try pipes.send(#"{"rid":\#(hls.rid),"ok":true,"hls_url":"https://example.invalid/list","expire":100}"#)
        #expect(try await second.value.hlsURL?.lastPathComponent == "list")
        await client.shutdown()
    }

    @Test func aBrokenWriteFailsAllRequestsOnThatConnection() async throws {
        let pipes = WorkerPipes()
        let client = WorkerClient(connect: { pipes.connection }, firstTimeout: .seconds(1), parallel: 2)
        let first = Task { try await client.resolve("aaaaaaaaaaa") }
        _ = try await pipes.next()
        try pipes.input.fileHandleForWriting.close()
        await #expect(throws: WorkerError.crashed) { try await client.resolve("bbbbbbbbbbb") }
        await #expect(throws: WorkerError.crashed) { try await first.value }
        await client.shutdown()
    }

    @Test func aRetryCannotRaceTheCancelledDownloadWritingTheSameFile() async throws {
        let pipes = WorkerPipes()
        let client = WorkerClient(connect: { pipes.connection }, firstTimeout: .seconds(2), parallel: 2)
        let dir = FileManager.default.temporaryDirectory
        let first = Task { try await client.download("aaaaaaaaaaa", to: dir) { _ in } }
        let request = try await pipes.next()
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        let cancel = try await pipes.next()
        #expect(cancel.op == "cancel" && cancel.target == request.rid)
        try pipes.send(#"{"rid":\#(cancel.rid),"ok":true}"#)
        let retry = Task { try await client.download("aaaaaaaaaaa", to: dir) { _ in } }
        try await Task.sleep(for: .milliseconds(25))
        #expect(!pipes.hasRequest)
        try pipes.send(#"{"rid":\#(request.rid),"ok":false,"error":"cancelled"}"#)
        let next = try await pipes.next()
        try pipes.send(#"{"rid":\#(next.rid),"ok":true,"file":"video.mp4","bytes":123}"#)
        #expect(try await retry.value.bytes == 123)
        await client.shutdown()
    }
}

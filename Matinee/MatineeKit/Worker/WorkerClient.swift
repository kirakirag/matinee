import Foundation
import os

/// A running worker: requests go to `input`, reply lines come from `output` (stderr lines from `errors`), and `stop`
/// ends it. On the Mac it is a process; the iOS app runs the worker in-process on pipes.
public struct WorkerConnection: Sendable {
    public let input: FileHandle
    public let output: FileHandle
    public let errors: FileHandle?
    public let stop: @Sendable () -> Void

    public init(input: FileHandle, output: FileHandle, errors: FileHandle?, stop: @escaping @Sendable () -> Void) {
        self.input = input
        self.output = output
        self.errors = errors
        self.stop = stop
    }
}

/// Talks to the long-lived yt-dlp worker (`matinee_worker.py`) over JSON lines on stdin/stdout.
/// The worker starts on first use; if it exits, pending requests fail with `.crashed` and the next
/// request starts a new one. Up to `parallel` requests are sent at once (the worker runs them concurrently);
/// the rest queue here, and each one's timeout starts when it is sent. A request that times out kills the
/// worker, failing the others in flight with it, and the queue moves on to a fresh one.
public actor WorkerClient {
    private let connect: @Sendable () throws -> WorkerConnection
    private let timeout: Duration
    private let firstTimeout: Duration
    private let parallel: Int
    /// Begun by a bot check in any reply; the lookups nobody asked for fail while it lasts.
    nonisolated let pause: BackgroundPause?
    private static let log = Logger(subsystem: "local.kirakirag.matinee", category: "worker")
    /// MATINEE_WORKER_DEBUG=1 in the app's environment: the worker logs verbosely and its stderr is echoed.
    private static let debugEcho = ProcessInfo.processInfo.environment["MATINEE_WORKER_DEBUG"] == "1"

    private var connection: WorkerConnection?
    private var generation = 0
    private var nextRid = 1
    private typealias Progress = @Sendable (DownloadProgress) -> Void

    private struct Request {
        let rid: Int
        let line: Data
        let destination: URL?
        var continuation: CheckedContinuation<Data, any Error>?
        var progress: Progress?
        var timer: Task<Void, Never>?
    }

    private var queue: [Request] = []
    private var inFlight: [Int: Request] = [:]
    /// Whether the current worker has answered yet; until then requests get `firstTimeout` (it may still be loading).
    private var responded = false

    /// `connect` starts a worker; it is called again after one ends or is stopped.
    public init(connect: @escaping @Sendable () throws -> WorkerConnection,
                timeout: Duration = .seconds(30), firstTimeout: Duration = .seconds(90), parallel: Int = 1,
                pause: BackgroundPause? = nil) {
        self.connect = connect
        self.pause = pause
        self.timeout = timeout
        self.firstTimeout = firstTimeout
        self.parallel = max(parallel, 1)
    }

    #if os(macOS)
    /// The worker as a process of its own.
    public init(executable: URL, arguments: [String], workingDirectory: URL, environment: [String: String],
                timeout: Duration = .seconds(30), firstTimeout: Duration = .seconds(90), parallel: Int = 1,
                pause: BackgroundPause? = nil) {
        self.init(connect: {
            try Self.launch(executable: executable, arguments: arguments, workingDirectory: workingDirectory,
                            environment: environment)
        }, timeout: timeout, firstTimeout: firstTimeout, parallel: parallel, pause: pause)
    }

    /// The worker bundled in `Runtime.bundle`, run with its cwd and caches in the container's Caches folder.
    public static func bundled(parallel: Int = 1, timeout: Duration = .seconds(30)) -> WorkerClient {
        let runtime = Bundle.main.url(forResource: "Runtime", withExtension: "bundle")
            ?? Bundle.main.resourceURL!.appending(path: "Runtime.bundle")
        let mpv = Bundle.main.url(forResource: "Mpv", withExtension: "bundle")
            ?? Bundle.main.resourceURL!.appending(path: "Mpv.bundle")
        let caches = URL.cachesDirectory.appending(path: "Worker")
        try? FileManager.default.createDirectory(at: caches.appending(path: "tmp"), withIntermediateDirectories: true)
        var environment = [
            "HOME": caches.path,
            "XDG_CACHE_HOME": caches.path,
            "DENO_DIR": caches.appending(path: "deno").path,
            "TMPDIR": caches.appending(path: "tmp").path,
            "MATINEE_DENO": runtime.appending(path: "deno").path,
            "MATINEE_FFMPEG": mpv.appending(path: "bin/ffmpeg").path,   // merges downloads' video and audio
        ]
        if debugEcho { environment["MATINEE_WORKER_DEBUG"] = "1" }
        return WorkerClient(
            executable: runtime.appending(path: "python/bin/python3"),
            arguments: ["-I", runtime.appending(path: "matinee_worker.py").path],
            workingDirectory: caches,
            environment: environment,
            timeout: timeout,
            parallel: parallel,
            pause: .shared)
    }

    private static func launch(executable: URL, arguments: [String], workingDirectory: URL,
                               environment: [String: String]) throws -> WorkerConnection {
        signal(SIGPIPE, SIG_IGN)   // a dead worker must surface as a write error, not kill the app
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        p.currentDirectoryURL = workingDirectory
        p.environment = environment
        let input = Pipe(), output = Pipe(), errors = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = errors
        do { try p.run() } catch { throw WorkerError.failed("cannot start worker: \(error.localizedDescription)") }
        let stdin = input.fileHandleForWriting
        return WorkerConnection(input: stdin, output: output.fileHandleForReading,
                                errors: errors.fileHandleForReading) {
            try? stdin.close()
            guard p.isRunning else { return }
            let pid = p.processIdentifier
            let ownGroup = pid > 1 && getpgid(pid) == pid   // the worker made its own group; never signal ours
            p.terminate()
            if ownGroup { kill(-pid, SIGKILL) }   // takes Deno and anything else it started along
        }
    }
    #endif

    public func resolve(_ id: String, clients: [String]? = nil, maxHeight: Int? = nil, container: String? = nil) async throws -> Resolved {
        guard VideoID.isValid(id) else { throw WorkerError.invalidID }
        var fields: [String: Any] = ["op": "resolve", "id": id]
        fields["clients"] = clients
        fields["max_height"] = maxHeight
        fields["container"] = container
        return try await request(fields, keys: .useDefaultKeys)
    }

    /// The video's HLS stream for AVPlayer.
    public func hls(_ id: String, clients: [String]? = nil) async throws -> HLSStream {
        guard VideoID.isValid(id) else { throw WorkerError.invalidID }
        var fields: [String: Any] = ["op": "hls", "id": id]
        fields["clients"] = clients
        return try await request(fields, keys: .useDefaultKeys)
    }

    public func list(_ url: YouTubeURL, first n: Int) async throws -> ListPage {
        guard let url = url.url else { throw WorkerError.invalidID }
        return try await page(["op": "list", "url": url.absoluteString, "n": n])
    }

    public func more(cursor: Int, n: Int) async throws -> ListPage {
        try await page(["op": "more", "cursor": cursor, "n": n])
    }

    /// The first `n` (1…100) of the video's top-level comments, best first. Read-only.
    public func comments(of id: String, first n: Int) async throws -> CommentPage {
        guard VideoID.isValid(id) else { throw WorkerError.invalidID }
        return try await request(["op": "comments", "id": id, "n": n])
    }

    /// The next `n` comments after a page that wasn't `done`.
    public func moreComments(cursor: Int, n: Int) async throws -> CommentPage {
        try await request(["op": "more", "cursor": cursor, "n": n])
    }

    /// The next `n` replies to comment `id`, from the comments cursor of its first page.
    public func replies(cursor: Int, of id: String, n: Int) async throws -> ReplyPage {
        try await request(["op": "replies", "cursor": cursor, "id": id, "n": n])
    }

    private func page(_ fields: [String: Any]) async throws -> ListPage {
        let reply: ListPage = try await request(fields)
        return reply.keepingValidEntries()
    }

    /// The videos the watch page suggests next, in its order.
    public func related(of id: String) async throws -> [ListedEntry] {
        guard VideoID.isValid(id) else { throw WorkerError.invalidID }
        struct Reply: Decodable { let videos: [ListedEntry] }
        try checkPause()
        let reply: Reply = try await request(["op": "related", "id": id])
        return reply.videos.filter(\.hasValidID)
    }

    /// Cleaned descriptions of the videos, fetched a second apart: 5 per request, so each stays well inside the
    /// request timeout (which would restart the worker), with a second between requests. A bot check ends it early.
    public func descriptions(of ids: [String]) async throws -> [String: String] {
        guard ids.allSatisfy(VideoID.isValid) else { throw WorkerError.invalidID }
        struct Reply: Decodable { let descriptions: [String: String]; let stopped: Bool }
        var out: [String: String] = [:]
        for start in stride(from: 0, to: ids.count, by: 5) {
            if start > 0 { try await Task.sleep(for: .seconds(1)) }
            if pause?.isActive == true { break }
            let reply: Reply = try await request(["op": "descriptions", "ids": Array(ids[start..<min(start + 5, ids.count)])])
            out.merge(reply.descriptions.filter { VideoID.isValid($0.key) }) { $1 }
            if reply.stopped { break }
        }
        return out
    }

    /// Playlists of the video's channel that may contain it; the caller checks membership.
    public func playlists(of id: String) async throws -> [ChannelPlaylist] {
        guard VideoID.isValid(id) else { throw WorkerError.invalidID }
        struct Reply: Decodable { let playlists: [ChannelPlaylist] }
        try checkPause()
        let reply: Reply = try await request(["op": "playlists", "id": id], keys: .useDefaultKeys)
        return reply.playlists.filter { PlaylistID.isValid($0.id) }
    }

    /// Downloads the video into `dir` as `<id>.mp4`, or its sound as `<id>.m4a`, reporting progress as it goes. Each progress line restarts the
    /// request's timeout, so only a stalled download times out. Cancelling the task stops the download in the worker.
    public func download(_ id: String, to dir: URL, maxHeight: Int? = nil, soundOnly: Bool = false,
                         progress: @escaping @Sendable (DownloadProgress) -> Void) async throws -> Downloaded {
        guard VideoID.isValid(id) else { throw WorkerError.invalidID }
        var fields: [String: Any] = ["op": "download", "id": id, "dir": dir.path]
        fields["max_height"] = maxHeight
        if soundOnly { fields["sound_only"] = true }
        return try await request(fields, destination: DownloadFiles.file(videoId: id, soundOnly: soundOnly, in: dir), progress: progress)
    }

    /// Starts the worker ahead of the first request. A failed warm-up never prevents a later retry.
    @discardableResult
    public func warmUp() async -> Bool {
        (try? await send(["op": "warm"])) != nil
    }

    private func checkPause() throws {
        if pause?.isActive == true { throw WorkerError.failed("Paused for up to 12 hours: YouTube blocked this connection.") }
    }

    // MARK: Request queue

    private func request<Reply: Decodable>(_ fields: [String: Any],
                                           keys: JSONDecoder.KeyDecodingStrategy = .convertFromSnakeCase,
                                           destination: URL? = nil, progress: Progress? = nil) async throws -> Reply {
        let data = try await send(fields, destination: destination, progress: progress)
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = keys
            return try decoder.decode(Reply.self, from: data)
        } catch {
            throw WorkerError.failed("bad response: \(error)")
        }
    }

    private func encode(_ fields: [String: Any]) throws -> (Int, Data) {
        let rid = nextRid
        nextRid += 1
        var line = try JSONSerialization.data(withJSONObject: fields.merging(["rid": rid]) { $1 })
        line.append(UInt8(ascii: "\n"))
        return (rid, line)
    }

    private func send(_ fields: [String: Any], destination: URL? = nil, progress: Progress? = nil) async throws -> Data {
        try Task.checkCancellation()
        let (rid, line) = try encode(fields)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.append(Request(rid: rid, line: line, destination: destination,
                                     continuation: continuation, progress: progress))
                sendNext()
            }
        } onCancel: {
            Task { await self.cancel(rid) }
        }
    }

    /// Release the caller immediately. A sent request still occupies a worker slot until its reply or
    /// timeout. In particular a download may still be cleaning up files after the cancel acknowledgement.
    private func cancel(_ rid: Int) {
        if let index = queue.firstIndex(where: { $0.rid == rid }) {
            queue.remove(at: index).continuation?.resume(throwing: CancellationError())
            return
        }
        guard let continuation = inFlight[rid]?.continuation else { return }
        inFlight[rid]?.continuation = nil
        inFlight[rid]?.progress = nil
        continuation.resume(throwing: CancellationError())
        guard inFlight[rid]?.destination != nil else { return }
        do {
            let (_, line) = try encode(["op": "cancel", "target": rid])
            try connection?.input.write(contentsOf: line)
        } catch {
            failConnection()
            sendNext()
        }
    }

    private func sendNext() {
        while inFlight.count < parallel, !queue.isEmpty {
            guard let index = queue.firstIndex(where: { request in
                guard let destination = request.destination else { return true }
                return !inFlight.values.contains { $0.destination == destination }
            }) else { return }
            let request = queue.remove(at: index)
            do {
                try startIfNeeded()
                try connection?.input.write(contentsOf: request.line)
                inFlight[request.rid] = request
                startTimer(request.rid, responded ? timeout : firstTimeout)
            } catch let error as WorkerError {
                request.continuation?.resume(throwing: error)
            } catch {
                request.continuation?.resume(throwing: WorkerError.crashed)
                failConnection()
            }
        }
    }

    private func startTimer(_ rid: Int, _ timeout: Duration) {
        inFlight[rid]?.timer?.cancel()
        inFlight[rid]?.timer = Task { [weak self] in
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            await self?.timedOut(rid)
        }
    }

    public func shutdown() {
        failConnection()
        let queued = queue
        queue.removeAll()
        for request in queued { request.continuation?.resume(throwing: WorkerError.crashed) }
    }

    // MARK: Connection

    private func startIfNeeded() throws {
        guard connection == nil else { return }
        let c = try connect()
        generation += 1
        let gen = generation
        connection = c
        responded = false
        // Reads happen on Dispatch (readabilityHandler), not in the Swift concurrency pool: FileHandle.bytes
        // blocks pool threads, and a few workers' readers were enough to starve every actor.
        let lines = Self.lines(of: c.output)
        Task { [weak self] in
            for await line in lines { await self?.receive(line, from: gen) }
            await self?.ended(gen)
        }
        guard let errors = c.errors else { return }
        let errorLines = Self.lines(of: errors)
        Task.detached {
            for await data in errorLines {
                let line = String(decoding: data, as: UTF8.self)
                Self.log.debug("\(line)")
                if Self.debugEcho { FileHandle.standardError.write(Data("worker: \(line)\n".utf8)) }
            }
        }
    }

    /// Scan only new bytes. A large listing can span many chunks, including a split UTF-8 character.
    private static func lines(of handle: FileHandle) -> AsyncStream<Data> {
        AsyncStream { continuation in
            let pending = LineBuffer()
            handle.readabilityHandler = { h in
                let chunk = h.availableData
                guard !chunk.isEmpty else {
                    h.readabilityHandler = nil
                    if !pending.data.isEmpty { continuation.yield(pending.data) }
                    continuation.finish()
                    return
                }
                var remainder = chunk[...]
                while let newline = remainder.firstIndex(of: UInt8(ascii: "\n")) {
                    pending.data.append(remainder[..<newline])
                    continuation.yield(pending.data)
                    pending.data = Data()
                    remainder = remainder[remainder.index(after: newline)...]
                }
                pending.data.append(remainder)
            }
        }
    }

    /// Only touched by a single handle's serial readability handler.
    private final class LineBuffer: @unchecked Sendable { var data = Data() }

    private struct Header: Decodable {
        let rid: Int?
        let ok: Bool?
        let error: String?
        let event: String?
        let stopped: Bool?
    }

    private func receive(_ data: Data, from gen: Int) {
        guard gen == generation else { return }
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else {
            Self.log.error("worker sent an unexpected line")
            return
        }
        // Ready notifications, cancel acknowledgements and late replies have no matching request.
        guard let rid = header.rid, inFlight[rid] != nil else { return }
        responded = true
        if header.event == "progress" {
            guard let report = inFlight[rid]?.progress,
                  let progress = try? JSONDecoder().decode(DownloadProgress.self, from: data) else { return }
            startTimer(rid, timeout)
            report(progress)
            return
        }
        guard let request = inFlight.removeValue(forKey: rid) else { return }
        request.timer?.cancel()
        if header.stopped == true || header.error.map(BackgroundPause.isBotCheck) == true { pause?.begin() }
        if header.ok == true {
            request.continuation?.resume(returning: data)
        } else {
            request.continuation?.resume(throwing: WorkerError.failed(header.error ?? "unknown error"))
        }
        sendNext()
    }

    private func ended(_ gen: Int) {
        guard gen == generation else { return }
        failConnection()
        sendNext()
    }

    private func timedOut(_ rid: Int) {
        guard !Task.isCancelled, inFlight[rid] != nil else { return }
        failConnection(timeout: rid)
        sendNext()
    }

    /// Only requests sent to this worker die with it. Queued work can run on a fresh connection.
    private func failConnection(timeout: Int? = nil) {
        generation += 1
        connection?.stop()
        connection = nil
        let sent = inFlight
        inFlight.removeAll()
        for (rid, request) in sent {
            request.timer?.cancel()
            request.continuation?.resume(throwing: rid == timeout ? WorkerError.timedOut : WorkerError.crashed)
        }
    }
}

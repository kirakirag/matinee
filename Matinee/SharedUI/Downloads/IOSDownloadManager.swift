#if os(iOS)
import AVFoundation
import Foundation
import MatineeKit
import Observation
import os

struct DownloadItemProgress: Equatable, Sendable {
    let downloaded: Int64
    let total: Int64?

    var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(max(Double(downloaded) / Double(total), 0), 1)
    }
}

/// Resolves H.264/AAC streams and lets iOS transfer them in the background. A job survives a relaunch
/// in state.json. Its URLSession task identifiers distinguish a retry from an earlier cancelled transfer.
@MainActor @Observable final class DownloadManager {
    nonisolated static let sessionIdentifier = "local.kirakirag.matinee.ios.downloads"
    nonisolated static let defaultDirectory = URL.applicationSupportDirectory
        .appending(path: "Matinee/Downloads", directoryHint: .isDirectory)

    private static let log = Logger(subsystem: "local.kirakirag.matinee.ios", category: "downloads")
    private static let maxConcurrent = 2

    private enum Part: String, CaseIterable { case video, audio }

    private struct PartState: Codable {
        let url: URL
        let headers: [String: String]
        var bytesWritten: Int64 = 0
        var totalBytes: Int64 = 0
        var finished = false
        var taskID: Int?
    }

    private struct Job: Codable {
        let videoId: String
        let maxHeight: Int?
        let expire: Date
        var availableAt: Date?
        var paused = false
        var subtitles: [SubtitleTrack] = []
        var video: PartState?
        var audio: PartState?

        subscript(part: Part) -> PartState? {
            get { part == .video ? video : audio }
            set {
                if part == .video { video = newValue } else { audio = newValue }
            }
        }

        var complete: Bool { video?.finished == true && audio?.finished != false }
    }

    private(set) var items: [Download] = []
    private(set) var progress: [String: DownloadItemProgress] = [:]
    private(set) var totalBytes: Int64 = 0
    private(set) var notice: String?
    private var pausedIds: Set<String> = []

    var activeCount: Int { items.count { $0.state == .downloading || ($0.state == .queued && !isPaused($0.videoId)) } }

    let directory: URL
    private let store: Store
    private let worker: WorkerClient
    private let extras: DownloadExtras
    private let backgroundEvents: BackgroundDownloadEvents

    @ObservationIgnored var playingVideoId: (() -> String?)?
    @ObservationIgnored private var jobs: [String: Job] = [:]
    @ObservationIgnored private var activeTasks: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var pausing: [String: Int] = [:]
    @ObservationIgnored private var processing: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var session: URLSession?
    @ObservationIgnored private var reconnecting = false
    @ObservationIgnored private lazy var storageLimit = DownloadLimit(
        store: store, directory: directory, playing: { [weak self] in self?.playingVideoId?() }
    ) { [weak self] ids, notice in
        guard let self else { return }
        if ids.allSatisfy({ self.delete($0) }) { self.showNotice(notice) }
    }

    private var stateFileURL: URL { directory.appending(path: "state.json") }

    static func backgroundConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        PrivateHTTP.disableCookiesAndCredentials(in: config)
        return config
    }

    init(store: Store, worker: WorkerClient, sponsorBlock: SponsorBlockService,
         directory: URL = DownloadManager.defaultDirectory,
         backgroundEvents: BackgroundDownloadEvents = BackgroundDownloadEvents(),
         configuration: URLSessionConfiguration? = DownloadManager.backgroundConfiguration()) {
        self.store = store
        self.worker = worker
        self.directory = directory
        self.backgroundEvents = backgroundEvents
        extras = DownloadExtras(directory: directory, sponsorBlock: sponsorBlock)
        loadState()
        storageLimit.enforce()

        if let configuration {
            // Callbacks must run in order with pause/delete, and the temp file has to be moved
            // before didFinishDownloadingTo returns. The delegate only does bookkeeping and renames.
            reconnecting = true
            let session = URLSession(configuration: configuration, delegate: Delegate(self), delegateQueue: .main)
            self.session = session
            Task {
                let (_, _, downloads) = await session.tasks
                reconnect(downloads)
            }
        }
    }

    func isPaused(_ videoId: String) -> Bool { pausedIds.contains(videoId) }

    func localFile(for videoId: String) -> URL? {
        localCopy(for: videoId)?.file
    }

    func localCopy(for videoId: String) -> (file: URL, download: Download)? {
        guard let item = items.first(where: { $0.videoId == videoId }),
              let file = LocalCopy.file(for: item, in: directory) else { return nil }
        return (file, item)
    }

    func state(for videoId: String) -> Download.State? { items.first { $0.videoId == videoId }?.state }

    // MARK: Actions

    func save(videoId: String, title: String, channelName: String, channelId: String?,
              lengthSeconds: Int?, maxHeight: Int? = nil) {
        guard VideoID.isValid(videoId) else { return }
        if let state = state(for: videoId) {
            switch state {
            case .done where localFile(for: videoId) == nil:
                guard delete(videoId) else { return }
            case .failed:
                retry(videoId, maxHeight: maxHeight)
                return
            case .queued where isPaused(videoId):
                resume(videoId)
                return
            default: return
            }
        }

        let item = Download(videoId: videoId, title: title, channelName: channelName, channelId: channelId,
                            lengthSeconds: lengthSeconds, state: .queued, bytes: nil, addedAt: .now)
        items.insert(item, at: 0)
        jobs[videoId] = Job(videoId: videoId, maxHeight: maxHeight ?? Self.defaultMaxHeight(), expire: .distantPast)
        persistRow(item)
        saveState()
        showNotice("Saving “\(title.isEmpty ? videoId : title)” for offline")
        startNext()
    }

    func pause(_ videoId: String) {
        guard let state = state(for: videoId), state == .downloading || state == .queued,
              !isPaused(videoId) else { return }
        pausedIds.insert(videoId)
        processing.removeValue(forKey: videoId)?.cancel()
        jobs[videoId, default: Job(videoId: videoId, maxHeight: Self.defaultMaxHeight(), expire: .distantPast)].paused = true
        for part in Part.allCases {
            let key = taskKey(videoId, part)
            guard let task = activeTasks.removeValue(forKey: key) else { continue }
            let id = task.taskIdentifier
            pausing[key] = id
            jobs[videoId]?[part]?.taskID = nil
            task.cancel { [weak self] data in
                Task { @MainActor in
                    guard let self, self.pausing[key] == id else { return }
                    self.pausing[key] = nil
                    if let data { try? data.write(to: self.resumeFileURL(videoId, part), options: .atomic) }
                    self.startNext()
                }
            }
        }
        update(videoId) { $0.state = .queued }
        saveState()
        startNext()
    }

    func resume(_ videoId: String) {
        guard pausedIds.remove(videoId) != nil else { return }
        jobs[videoId]?.paused = false
        saveState()
        startNext()
    }

    func retry(_ videoId: String, maxHeight: Int? = nil) {
        guard case .failed = state(for: videoId) else { return }
        let quality = maxHeight ?? jobs[videoId]?.maxHeight ?? Self.defaultMaxHeight()
        removePartFiles(videoId)
        jobs[videoId] = Job(videoId: videoId, maxHeight: quality, expire: .distantPast)
        update(videoId) { $0.state = .queued }
        saveState()
        startNext()
    }

    @discardableResult func delete(_ videoId: String) -> Bool {
        guard state(for: videoId) != nil else { return false }
        pausedIds.remove(videoId)
        cancelWork(videoId)
        extras.cancel(videoId)
        jobs[videoId] = nil
        defer {
            recomputeTotalBytes()
            saveState()
            startNext()
        }
        // Serialize deletion with re-saving the same ID, including its row and its files.
        do {
            try DownloadFiles.removeAll(videoId: videoId, in: directory)
            try store.removeDownload(videoId: videoId)
            items.removeAll { $0.videoId == videoId }
            storageLimit.removed(videoId)
            return true
        } catch {
            let message = "Couldn't remove download: \(error.localizedDescription)"
            update(videoId) { $0.state = .failed(message) }
            showNotice(message)
            return false
        }
    }

    func watched(_ videoId: String) {
        guard let d = items.first(where: { $0.videoId == videoId }), d.state == .done else { return }
        guard delete(videoId) else { return }
        showNotice("Removed watched “\(d.title.isEmpty ? videoId : d.title)” from Downloads")
    }

    // MARK: Queue and background transfers

    private func startNext() {
        guard session != nil, !reconnecting else { return }
        var slots = Self.maxConcurrent - items.count { $0.state == .downloading }
        for item in items.reversed() where slots > 0 && item.state == .queued {
            let id = item.videoId
            guard !isPaused(id), Part.allCases.allSatisfy({ pausing[taskKey(id, $0)] == nil }) else { continue }
            slots -= 1
            start(id)
        }
    }

    private func start(_ videoId: String) {
        update(videoId) { $0.state = .downloading }
        if let job = jobs[videoId], job.video != nil,
           job.complete || job.expire.timeIntervalSinceNow > 60 || hasAllTransfers(for: job) {
            startPendingParts(for: videoId)
            return
        }

        // Resume data embeds the old signed URL. Never combine it or a completed part with a fresh resolution.
        cancelWork(videoId)
        removePartFiles(videoId)
        let height = jobs[videoId]?.maxHeight ?? Self.defaultMaxHeight()
        jobs[videoId] = Job(videoId: videoId, maxHeight: height, expire: .distantPast)
        processing[videoId] = Task {
            do {
                let stream = try await worker.resolve(videoId, maxHeight: height, container: "mp4")
                guard !Task.isCancelled else { return }
                processing[videoId] = nil
                update(videoId) { d in
                    if d.title.isEmpty { d.title = stream.title ?? "" }
                    if d.channelName.isEmpty { d.channelName = stream.channel ?? "" }
                    d.channelId = d.channelId ?? stream.channelId
                    d.lengthSeconds = d.lengthSeconds ?? stream.duration.map { Int($0) }
                }
                jobs[videoId] = Job(videoId: videoId, maxHeight: height, expire: stream.expire,
                                    availableAt: stream.availableAt, subtitles: stream.subtitles,
                                    video: PartState(url: stream.videoURL, headers: stream.headers),
                                    audio: stream.audioURL.map { PartState(url: $0, headers: stream.headers) })
                startPendingParts(for: videoId)
            } catch {
                if !Task.isCancelled { fail(videoId, message: PlaybackFailure.classify(error).message) }
            }
        }
    }

    private func hasAllTransfers(for job: Job) -> Bool {
        Part.allCases.allSatisfy { part in
            job[part]?.finished != false || activeTasks[taskKey(job.videoId, part)] != nil
        }
    }

    private func startPendingParts(for videoId: String) {
        guard let session, let job = jobs[videoId] else { return }
        if job.complete { return finalize(videoId, job: job) }
        var pending: [URLSessionDownloadTask] = []
        for part in Part.allCases {
            let key = taskKey(videoId, part)
            guard let state = job[part], !state.finished, activeTasks[key] == nil else { continue }
            let resumeURL = resumeFileURL(videoId, part)
            let task: URLSessionDownloadTask
            if let data = try? Data(contentsOf: resumeURL), !data.isEmpty {
                task = session.downloadTask(withResumeData: data)
                try? FileManager.default.removeItem(at: resumeURL)
            } else {
                var request = URLRequest(url: state.url)
                request.allHTTPHeaderFields = state.headers
                task = session.downloadTask(with: request)
                jobs[videoId]?[part]?.bytesWritten = 0
            }
            task.taskDescription = key
            if let date = job.availableAt, date > .now { task.earliestBeginDate = date }
            activeTasks[key] = task
            jobs[videoId]?[part]?.taskID = task.taskIdentifier
            pending.append(task)
        }
        // Persist ownership before a task can complete, even if the system suspends the app immediately.
        saveState()
        for task in pending { task.resume() }
    }

    private func reconnect(_ tasks: [URLSessionDownloadTask]) {
        var attached: Set<String> = []
        for task in tasks {
            guard let (id, part) = currentPart(for: task) else { task.cancel(); continue }
            let key = taskKey(id, part)
            activeTasks[key] = task
            jobs[id]?[part]?.taskID = task.taskIdentifier
            if task.state == .suspended { task.resume() }
            attached.insert(id)
        }
        for id in attached { start(id) }
        reconnecting = false
        startNext()
    }

    private func taskKey(_ videoId: String, _ part: Part) -> String { "\(videoId).\(part.rawValue)" }

    /// The system may deliver a completion before the initial list of surviving tasks arrives.
    /// Older versions only persisted a part's URL, so match that once during reconnection.
    private func currentPart(for task: URLSessionTask) -> (String, Part)? {
        guard let key = task.taskDescription, let dot = key.lastIndex(of: "."),
              let part = Part(rawValue: String(key[key.index(after: dot)...])) else { return nil }
        let id = String(key[..<dot])
        guard let job = jobs[id], !job.paused, let state = job[part], !state.finished,
              self.state(for: id) == .downloading || (reconnecting && self.state(for: id) == .queued) else { return nil }
        if let active = activeTasks[key] {
            guard active.taskIdentifier == task.taskIdentifier else { return nil }
        } else {
            guard reconnecting else { return nil }
            if let taskID = state.taskID {
                guard taskID == task.taskIdentifier else { return nil }
            } else {
                guard task.originalRequest?.url == state.url else { return nil }
            }
        }
        return (id, part)
    }

    private func received(_ task: URLSessionDownloadTask, written: Int64, expected: Int64) {
        guard let (id, part) = currentPart(for: task) else { return }
        jobs[id]?[part]?.bytesWritten = written
        if expected > 0 { jobs[id]?[part]?.totalBytes = expected }
        publishProgress(for: id)
    }

    func finished(_ task: URLSessionDownloadTask, at location: URL) {
        guard let (id, part) = currentPart(for: task) else { return }
        activeTasks[taskKey(id, part)] = nil
        guard let response = task.response as? HTTPURLResponse else {
            return fail(id, message: "The server didn't return a video.")
        }
        guard response.statusCode == 200 || response.statusCode == 206 else {
            return fail(id, message: "Download failed (HTTP \(response.statusCode)).")
        }
        let mime = response.mimeType ?? ""
        guard !mime.hasPrefix("text/"), mime != "application/json",
              let bytes = LocalCopy.fileSize(location), bytes > 0 else {
            return fail(id, message: "The server returned an empty or invalid video.")
        }

        let destination = partFileURL(id, part)
        do {
            if LocalCopy.fileSize(destination) != nil { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            return fail(id, message: "Couldn't save download: \(error.localizedDescription)")
        }
        jobs[id]?[part]?.taskID = nil
        jobs[id]?[part]?.bytesWritten = bytes
        jobs[id]?[part]?.totalBytes = bytes
        jobs[id]?[part]?.finished = true
        saveState()
        publishProgress(for: id)
        if !reconnecting, let job = jobs[id], job.complete { finalize(id, job: job) }
    }

    private func failed(_ task: URLSessionTask, error: Error) {
        // A task cancelled by pause or delete has already lost ownership of the part.
        guard let (id, _) = currentPart(for: task) else { return }
        fail(id, message: error.localizedDescription)
    }

    private func cancelWork(_ videoId: String) {
        processing.removeValue(forKey: videoId)?.cancel()
        for part in Part.allCases {
            let key = taskKey(videoId, part)
            pausing[key] = nil
            activeTasks.removeValue(forKey: key)?.cancel()
            jobs[videoId]?[part]?.taskID = nil
        }
        progress[videoId] = nil
    }

    private func fail(_ videoId: String, message: String) {
        cancelWork(videoId)
        update(videoId) { $0.state = .failed(String(message.prefix(200))) }
        saveState()
        startNext()
    }

    // MARK: Finishing

    private func finalize(_ videoId: String, job: Job) {
        let video = partFileURL(videoId, .video)
        let output = directory.appending(path: "\(videoId).mp4")
        processing[videoId] = Task {
            // An export can outlive cancellation. It must only write to its own unique temporary file.
            let temp = directory.appending(path: "\(UUID().uuidString).mux.mp4")
            defer { try? FileManager.default.removeItem(at: temp) }
            do {
                let ready: URL
                if job.audio != nil {
                    try await Self.mux(video: video, audio: partFileURL(videoId, .audio), to: temp)
                    ready = temp
                } else {
                    guard try await AVURLAsset(url: video).loadTracks(withMediaType: .video).first != nil else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    ready = video
                }
                try Task.checkCancellation()
                guard let bytes = LocalCopy.fileSize(ready), bytes > 0 else { throw CocoaError(.fileReadCorruptFile) }
                if LocalCopy.fileSize(output) != nil { try FileManager.default.removeItem(at: output) }
                try FileManager.default.moveItem(at: ready, to: output)
                processing[videoId] = nil
                jobs[videoId] = nil
                progress[videoId] = nil
                update(videoId) {
                    $0.state = .done
                    $0.bytes = Int(bytes)
                }
                removePartFiles(videoId)
                saveState()
                recomputeTotalBytes()
                extras.save(videoId, tracks: job.subtitles)
                storageLimit.enforce(saved: videoId)
                startNext()
            } catch {
                if !Task.isCancelled { fail(videoId, message: "Couldn't finish video: \(error.localizedDescription)") }
            }
        }
    }

    /// Joins separate MP4 (H.264) video and M4A (AAC) audio tracks with passthrough export (zero re-encoding, no ffmpeg).
    @concurrent static func mux(video: URL, audio: URL, to output: URL) async throws {
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)

        guard let srcVideo = try await videoAsset.loadTracks(withMediaType: .video).first,
              let dstVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let videoDuration = try await videoAsset.load(.duration)
        try dstVideo.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration), of: srcVideo, at: .zero)
        dstVideo.preferredTransform = try await srcVideo.load(.preferredTransform)

        guard let srcAudio = try await audioAsset.loadTracks(withMediaType: .audio).first,
              let dstAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let audioDuration = try await audioAsset.load(.duration)
        let span = min(videoDuration, audioDuration)
        guard span > .zero else { throw CocoaError(.fileReadCorruptFile) }
        try dstAudio.insertTimeRange(CMTimeRange(start: .zero, duration: span), of: srcAudio, at: .zero)
        try Task.checkCancellation()

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw CocoaError(.featureUnsupported)
        }
        session.shouldOptimizeForNetworkUse = true
        try await session.export(to: output, as: .mp4)
    }

    // MARK: Persistence

    private func loadState() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let rows = try store.downloads().filter { VideoID.isValid($0.videoId) }
            items = DownloadQueue.requeueInterrupted(rows)
            for (old, new) in zip(rows, items) where old != new { persistRow(new) }
            recomputeTotalBytes()
            guard FileManager.default.fileExists(atPath: stateFileURL.path) else { return }
            let saved = try JSONDecoder().decode([String: Job].self, from: Data(contentsOf: stateFileURL))
            for item in items where item.state != .done {
                let id = item.videoId
                guard var job = saved[id], job.videoId == id else { continue }
                if job.paused && item.state == .queued { pausedIds.insert(id) }
                for part in Part.allCases where job[part]?.finished == true {
                    // Older versions used .part for both media types. AVFoundation needs a recognized
                    // extension when loading a local asset, even when the bytes are a valid MP4.
                    let old = directory.appending(path: "\(id).\(part.rawValue).part")
                    if FileManager.default.fileExists(atPath: old.path) {
                        try? FileManager.default.moveItem(at: old, to: partFileURL(id, part))
                    }
                    if (LocalCopy.fileSize(partFileURL(id, part)) ?? 0) <= 0 {
                        job[part]?.finished = false
                        job[part]?.bytesWritten = 0
                    }
                }
                jobs[id] = job
                if item.state == .queued { publishProgress(for: id) }
            }
        } catch { persistenceError(error) }
    }

    private func saveState() {
        do { try JSONEncoder().encode(jobs).write(to: stateFileURL, options: .atomic) }
        catch { persistenceError(error) }
    }

    private func update(_ videoId: String, _ change: (inout Download) -> Void) {
        guard let i = items.firstIndex(where: { $0.videoId == videoId }) else { return }
        change(&items[i])
        persistRow(items[i])
    }

    private func persistRow(_ item: Download) {
        // Only lifecycle transitions reach SQLite. Progress callbacks stay in memory.
        do { try store.upsertDownload(item) }
        catch { persistenceError(error) }
    }

    private func persistenceError(_ error: Error) {
        Self.log.error("Download state: \(error.localizedDescription)")
        showNotice("Couldn't save download state: \(error.localizedDescription)")
    }

    private func publishProgress(for videoId: String) {
        guard let job = jobs[videoId] else { return }
        let downloaded = (job.video?.bytesWritten ?? 0) + (job.audio?.bytesWritten ?? 0)
        let vTotal = job.video?.totalBytes ?? 0
        let aTotal = job.audio?.totalBytes ?? 0
        let hasKnownTotal = (job.video != nil && vTotal > 0) && (job.audio == nil || aTotal > 0)
        progress[videoId] = DownloadItemProgress(downloaded: downloaded, total: hasKnownTotal ? (vTotal + aTotal) : nil)
    }

    private func recomputeTotalBytes() {
        totalBytes = items.filter { $0.state == .done }.reduce(0) { $0 + Int64($1.bytes ?? 0) }
    }

    private func removePartFiles(_ videoId: String) {
        for part in Part.allCases {
            try? FileManager.default.removeItem(at: partFileURL(videoId, part))
            try? FileManager.default.removeItem(at: resumeFileURL(videoId, part))
        }
    }

    private func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    private func partFileURL(_ videoId: String, _ part: Part) -> URL {
        directory.appending(path: videoId + (part == .video ? ".video.mp4" : ".audio.m4a"))
    }

    private func resumeFileURL(_ videoId: String, _ part: Part) -> URL {
        directory.appending(path: "\(videoId).\(part.rawValue).resume")
    }

    private static func defaultMaxHeight() -> Int? {
        let h = UserDefaults.standard.integer(forKey: "defaultQuality")
        return h > 0 ? h : nil
    }

    /// URLSession retains its delegate, so keep the reference back to the manager weak.
    @MainActor private final class Delegate: NSObject, @preconcurrency URLSessionDownloadDelegate {
        weak var owner: DownloadManager?

        init(_ owner: DownloadManager) { self.owner = owner }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            owner?.received(downloadTask, written: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            owner?.finished(downloadTask, at: location)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error { owner?.failed(task, error: error) }
        }

        func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            owner?.backgroundEvents.finish()
        }
    }
}

/// iOS may launch the app to deliver background events before the first SwiftUI view appears.
@MainActor final class BackgroundDownloadEvents {
    private var handlers: [() -> Void] = []

    func register(_ handler: @escaping () -> Void) { handlers.append(handler) }

    func finish() {
        let pending = handlers
        handlers.removeAll()
        for handler in pending { handler() }
    }
}
#endif

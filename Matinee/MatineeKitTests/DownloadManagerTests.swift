#if os(macOS) || os(iOS)
import Foundation
import MatineeKit
import Testing
#if os(iOS)
import AVFoundation
#endif

@MainActor struct DownloadManagerTests {
    private let id = "aaaaaaaaaaa"
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let store: Store
    private let worker = WorkerClient(connect: { throw WorkerError.crashed })

    init() throws {
        store = try Store.inMemory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func manager() -> DownloadManager {
        #if os(iOS)
        DownloadManager(store: store, worker: worker, sponsorBlock: SponsorBlockService(store: store),
                        directory: directory, configuration: nil)
        #else
        DownloadManager(store: store, worker: worker, sponsorBlock: nil, directory: directory)
        #endif
    }

    @Test func watchedOnlyRemovesFinishedDownloads() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let failed = Download(videoId: id, title: "", channelName: "", channelId: nil, lengthSeconds: nil,
                              state: .failed("Offline"), bytes: nil, addedAt: Date(timeIntervalSince1970: 123))
        try store.upsertDownload(failed)
        let downloads = manager()
        downloads.watched(id)
        #expect(downloads.items == [failed])
        #expect(try store.download(videoId: id) == failed)
    }

    @Test func canSaveAgainAfterFileIsRemoved() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.upsertDownload(Download(videoId: id, title: "", channelName: "", channelId: nil, lengthSeconds: nil,
                                          state: .done, bytes: 42, addedAt: .now))
        let downloads = manager()
        downloads.save(PlaybackItem(videoId: id, title: "Video"))
        #expect(downloads.items.count == 1)
        #expect(downloads.items.first?.state != .done)
        #expect(downloads.items.first?.bytes == nil)
        downloads.delete(id)
    }

    @Test func failedRemovalLeavesARetryableRecord() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.upsertDownload(Download(videoId: id, title: "", channelName: "", channelId: nil, lengthSeconds: nil,
                                          state: .done, bytes: 42, addedAt: .now))
        let downloads = manager()
        // The Downloads path was replaced with a file. Listing it must fail.
        try FileManager.default.removeItem(at: directory)
        try Data("unrelated".utf8).write(to: directory)
        downloads.watched(id)
        guard case .failed = downloads.items.first?.state else {
            Issue.record("The user needs a way to retry a failed deletion.")
            return
        }
        #expect(try store.download(videoId: id) == downloads.items.first)
        #expect(try Data(contentsOf: directory) == Data("unrelated".utf8))
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(downloads.delete(id))
        #expect(downloads.items.isEmpty)
        #expect(try store.download(videoId: id) == nil)
    }

    #if os(macOS)
    @Test func savedSoundStaysAfterListeningAndIsNotReplacedByTheVideo() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sound = Download(videoId: id, title: "", channelName: "", channelId: nil, lengthSeconds: nil,
                             state: .done, bytes: 1, addedAt: Date(timeIntervalSince1970: 123), soundOnly: true)
        try store.upsertDownload(sound)
        let file = directory.appending(path: "\(id).m4a")
        try Data("x".utf8).write(to: file)
        let downloads = manager()
        var notices: [String] = []
        downloads.onNotice = { notices.append($0) }
        downloads.watched(id)
        downloads.save(PlaybackItem(videoId: id), soundOnly: true)
        #expect(notices.isEmpty)
        downloads.save(PlaybackItem(videoId: id))
        #expect(notices == ["Already in Downloads as sound only"])
        #expect(downloads.items == [sound])
        #expect(downloads.delete(id))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func savingAgainAfterAFailureTakesTheNewChoice() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.upsertDownload(Download(videoId: id, title: "", channelName: "", channelId: nil, lengthSeconds: nil,
                                          state: .failed("Offline"), bytes: nil, addedAt: .now))
        let downloads = manager()
        downloads.save(PlaybackItem(videoId: id), soundOnly: true)
        #expect(downloads.items.map(\.soundOnly) == [true])
        #expect(try store.download(videoId: id)?.soundOnly == true)
        downloads.delete(id)
    }
    #endif

    #if os(iOS)
    @Test func finishingADownloadPreservesAnExistingFolder() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appending(path: "\(id).mp4")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: folder.appending(path: "notes"))
        let downloads = try await runTransfer(path: "sample")
        #expect(downloads.localFile(for: id) == nil)
        #expect(try Data(contentsOf: folder.appending(path: "notes")) == Data("keep".utf8))
    }

    @Test func backgroundLaunchFinishesEachCallbackOnce() {
        defer { try? FileManager.default.removeItem(at: directory) }
        let events = BackgroundDownloadEvents()
        var completions = 0
        events.register { completions += 1 }
        events.register { completions += 1 }
        #expect(completions == 0)
        events.finish()
        events.finish()
        #expect(completions == 2)

        let config = DownloadManager.backgroundConfiguration()
        #expect(config.identifier == DownloadManager.sessionIdentifier)
        #expect(config.httpShouldSetCookies == false)
        #expect(config.httpCookieStorage == nil)
        #expect(config.urlCredentialStorage == nil)
    }

    /// Simulates relaunch with a job written by the previous version, before task IDs were recorded.
    private func runTransfer(path: String, audio: Bool = false) async throws -> DownloadManager {
        try store.upsertDownload(Download(videoId: id, title: "", channelName: "", channelId: nil, lengthSeconds: nil,
                                          state: .downloading, bytes: nil, addedAt: .now))
        if path == "legacy" {
            try FileManager.default.copyItem(at: testFixture("sample.mp4"), to: directory.appending(path: "\(id).video.part"))
        }
        let part: [String: Any] = ["url": "https://example.invalid/\(path)", "headers": [:],
                                   "bytesWritten": 0, "totalBytes": 0, "finished": path == "legacy"]
        var job: [String: Any] = ["videoId": id, "expire": Date.now.timeIntervalSinceReferenceDate + 3_600,
                                  "paused": false, "subtitles": [], "video": part]
        if audio { job["audio"] = part }
        try JSONSerialization.data(withJSONObject: [id: job]).write(to: directory.appending(path: "state.json"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DownloadResponse.self]
        let sponsorBlock = SponsorBlockService(store: store) { _ in Data("[]".utf8) }
        let downloads = DownloadManager(store: store, worker: worker, sponsorBlock: sponsorBlock,
                                        directory: directory, configuration: config)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while downloads.activeCount > 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(downloads.activeCount == 0)
        return downloads
    }

    @Test(arguments: ["denied", "empty", "html", "corrupt"])
    func errorResponsesAreNeverPlayable(path: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloads = try await runTransfer(path: path)
        guard case .failed(let reason) = downloads.state(for: id) else {
            Issue.record("Expected an error for \(path)")
            return
        }
        if path == "denied" { #expect(reason.contains("403")) }
        #expect(try store.download(videoId: id)?.state == .failed(reason))
        #expect(downloads.localFile(for: id) == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "\(id).mp4").path))
    }

    @Test(arguments: ["legacy", "sample", "separate"])
    func downloadsAndPlaysBothTracks(mode: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloads = try await runTransfer(path: mode, audio: mode == "separate")
        #expect(try store.download(videoId: id)?.state == .done)
        let file = try #require(downloads.localFile(for: id))
        #expect(downloads.totalBytes == Int64(try Data(contentsOf: file).count))
        let asset = AVURLAsset(url: file)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
        downloads.watched(id)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try store.download(videoId: id) == nil)
    }

    @Test func pausePersistsAndDeleteDoesNotLeaveAQueuedRow() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = manager()
        original.save(PlaybackItem(videoId: id))
        original.pause(id)
        let restored = manager()
        #expect(restored.isPaused(id))
        #expect(restored.items.first?.state == .queued)
        restored.resume(id)
        restored.delete(id)
        let afterDelete = manager()
        #expect(!afterDelete.isPaused(id))
        #expect(afterDelete.items.isEmpty)
    }

    @Test func completionFromAnOldTaskCannotReplaceANewPart() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloads = manager()
        downloads.save(PlaybackItem(videoId: id))
        downloads.delete(id)
        downloads.save(PlaybackItem(videoId: id))
        let file = directory.appending(path: "\(id).video.mp4")
        try Data("new".utf8).write(to: file)
        let old = directory.appending(path: "old")
        try Data("old".utf8).write(to: old)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: try #require(URL(string: "https://example.invalid/video")))
        task.taskDescription = "\(id).video"
        downloads.finished(task, at: old)
        #expect(try Data(contentsOf: file) == Data("new".utf8))
    }
    #endif
}
#if os(iOS)
/// sample.mp4 is one second of black frames and silence generated locally with ffmpeg's color and anullsrc.
private final class DownloadResponse: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let url = try #require(request.url)
            let name = url.lastPathComponent
            let data: Data = switch name {
            case "sample", "separate": try Data(contentsOf: testFixture("sample.mp4"))
            case "empty": Data()
            default: Data("Sorry, this video is unavailable.".utf8)
            }
            let mime = name == "html" ? "text/html" : "video/mp4"
            let response = try #require(HTTPURLResponse(url: url, statusCode: name == "denied" ? 403 : 200,
                                                       httpVersion: nil, headerFields: ["Content-Type": mime]))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}
#endif
#endif

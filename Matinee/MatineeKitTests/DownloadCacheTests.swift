import Foundation
import Testing
@testable import MatineeKit

private let gb: Int64 = 1_000_000_000
private func entry(_ id: String, _ bytes: Int64, _ day: Double) -> DownloadCache.Entry {
    .init(videoId: id, bytes: bytes, lastUsed: Date(timeIntervalSince1970: day * 86_400))
}

@Test func noLimitDeletesNothing() {
    #expect(DownloadCache.evictions([entry("a", 40 * gb, 1)], limitGB: 0, keep: []).isEmpty)
    #expect(DownloadCache.byteLimit(0) == nil)
    #expect(DownloadCache.byteLimit(Int.max) == nil)
    #expect(DownloadCache.byteLimit(5) == 5 * gb)
}

@Test func noSpaceIsFreedByDeletingAnEmptyFile() {
    let files = [entry("empty", 0, 0), entry("b", 3 * gb, 1), entry("a", 3 * gb, 1)]
    #expect(DownloadCache.evictions(files, limitGB: 5, keep: []) == ["a"])
}

@Test func measuresOnlyCompletedFilesAndUsesTheLaterOfSaveAndPlayback() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try Store.inMemory()
    let saved = Date(timeIntervalSince1970: 100)
    let played = Date(timeIntervalSince1970: 300)
    for id in ["aaaaaaaaaaa", "bbbbbbbbbbb", "ccccccccccc", "ddddddddddd"] {
        try store.upsertDownload(Download(videoId: id, title: "", channelName: "", channelId: nil,
                                          lengthSeconds: nil, state: id == "ccccccccccc" ? .queued : .done,
                                          bytes: 42, addedAt: saved, soundOnly: id == "bbbbbbbbbbb"))
        if id != "ddddddddddd" {
            try Data(repeating: 1, count: 10).write(to: dir.appending(path: id == "bbbbbbbbbbb" ? "\(id).m4a" : "\(id).mp4"))
        }
        try store.upsert([HistoryEntry(videoId: id, title: "", channelId: nil, channelName: "",
                                       lengthSeconds: nil, publishedAt: nil,
                                       watchedAt: id == "aaaaaaaaaaa" ? played : .distantPast, positionSeconds: 1)])
    }
    let files = try await DownloadLimit.measure(store: store, in: dir)
    #expect(files.sorted(by: { $0.videoId < $1.videoId }) == [
        .init(videoId: "aaaaaaaaaaa", bytes: 10, lastUsed: played),
        .init(videoId: "bbbbbbbbbbb", bytes: 10, lastUsed: saved)
    ])
}

@Test func underTheLimitDeletesNothing() {
    #expect(DownloadCache.evictions([entry("a", 2 * gb, 1), entry("b", 2 * gb, 2)], limitGB: 5, keep: []).isEmpty)
}

@Test func overTheLimitDeletesLeastRecentlyUsedUntilItFits() {
    let e = [entry("new", 2 * gb, 5), entry("old", 2 * gb, 1), entry("mid", 2 * gb, 3), entry("recent", 1 * gb, 4)]
    // 7 GB in 5: dropping "old" leaves 5, which fits.
    #expect(DownloadCache.evictions(e, limitGB: 5, keep: []) == ["old"])
    #expect(DownloadCache.evictions(e, limitGB: 3, keep: []) == ["old", "mid"])
}

@Test func keptDownloadsAreSkippedEvenWhenAloneOverTheLimit() {
    let e = [entry("playing", 3 * gb, 1), entry("other", 3 * gb, 2), entry("saved", 6 * gb, 3)]
    #expect(DownloadCache.evictions(e, limitGB: 5, keep: ["playing", "saved"]) == ["other"])
}

@Test func finishedMeansPastTheCreditsOrTheLastTenth() {
    #expect(!DownloadCache.isFinished(position: 580, length: 600))
    #expect(DownloadCache.isFinished(position: 586, length: 600))
    #expect(!DownloadCache.isFinished(position: 0, length: 10))
    #expect(DownloadCache.isFinished(position: 9, length: 10))
    #expect(!DownloadCache.isFinished(position: 500, length: nil))
}

import Foundation
import Testing
import MatineeKit

private let gb: Int64 = 1_000_000_000
private func entry(_ id: String, _ bytes: Int64, _ day: Double) -> DownloadCache.Entry {
    .init(videoId: id, bytes: bytes, lastUsed: Date(timeIntervalSince1970: day * 86_400))
}

@Test func noLimitDeletesNothing() {
    #expect(DownloadCache.evictions([entry("a", 40 * gb, 1)], limitGB: 0, keep: []).isEmpty)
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

import Foundation
import Testing
import MatineeKit

private func parseFixture() throws -> [FeedVideo] { try RSSParser.parse(Data(contentsOf: testFixture("feed_channel.xml"))) }

private func iso(_ s: String) -> Date? { ISO8601DateFormatter().date(from: s) }

@Test func parsesEntries() throws {
    let videos = try parseFixture()
    #expect(videos.count == 2)
    let first = try #require(videos.first)
    #expect(first.videoId == "k3Jx9QpLm2A")
    #expect(first.title == "Building a Tiny Compiler in Rust")
    #expect(first.channelId == "UCq2fDk8Tn3ZbWm0yLpXeR7A")
    #expect(first.channelName == "Ferris Lab")
    #expect(first.publishedAt == iso("2026-10-30T15:00:12+00:00"))
    let second = try #require(videos.last)
    #expect(second.views == 1234)
    #expect(second.title.contains("&"))
}

@Test func onlyTheFeedHeaderCanOmitTheChannelPrefix() throws {
    let id = "UCq2fDk8Tn3ZbWm0yLpXeR7A"
    let bare = String(id.dropFirst(2))
    let other = "UC0000000000000000000001"
    func feed(header: String, entry: String) -> Data {
        Data("""
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015">
          <yt:channelId>\(header)</yt:channelId>
          <entry>
            <yt:videoId>k3Jx9QpLm2A</yt:videoId>
            <yt:channelId>\(entry)</yt:channelId>
            <title>Новое видео</title>
            <published>2026-10-30T15:00:12+00:00</published>
          </entry>
        </feed>
        """.utf8)
    }

    for header in [id, bare] {
        let videos = try RSSParser.parse(feed(header: header, entry: id), expectedChannelId: id)
        #expect(videos.map(\.channelId) == [id])
    }
    for (header, entry) in [(String(other.dropFirst(2)), id), (other, id), (bare, other), (bare, bare)] {
        #expect(throws: RSSParser.Error.malformed) {
            try RSSParser.parse(feed(header: header, entry: entry), expectedChannelId: id)
        }
    }
}

@Test func dropsShorts() throws {
    let ids = try parseFixture().map(\.videoId)
    #expect(!ids.contains("SHORTxxxxx1"))
}

@Test func rejectsEntriesWithInvalidIds() throws {
    let videos = try parseFixture()
    #expect(!videos.contains { $0.videoId == "bad/id" })
    #expect(videos.allSatisfy { VideoID.isValid($0.videoId) && ChannelID.isValid($0.channelId) })
}

@Test func malformedThrows() {
    #expect(throws: RSSParser.Error.malformed) { try RSSParser.parse(Data("<feed><entry>".utf8)) }
    #expect(RSSParser.Error.malformed.localizedDescription == "YouTube returned an unreadable channel feed.")
}

@Test func emptyFeedIsEmpty() throws {
    let empty = Data(#"<feed xmlns="http://www.w3.org/2005/Atom"></feed>"#.utf8)
    #expect(try RSSParser.parse(empty).isEmpty)
}

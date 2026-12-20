import Foundation

/// Parses a channel's YouTube Atom feed (`/feeds/videos.xml?channel_id=`). Shorts, and entries
/// with invalid IDs or missing fields, are dropped.
public enum RSSParser {
    public enum Error: LocalizedError {
        case malformed

        public var errorDescription: String? { "YouTube returned an unreadable channel feed." }
    }

    public static func parse(_ data: Data, expectedChannelId: String? = nil) throws -> [FeedVideo] {
        let collector = EntryCollector(expectedChannelId: expectedChannelId)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = collector
        guard parser.parse(), collector.isValidFeed else { throw Error.malformed }
        return collector.videos
    }
}

private final class EntryCollector: NSObject, XMLParserDelegate {
    private(set) var videos: [FeedVideo] = []
    private let expectedChannelId: String?
    private var root: String?
    private var mismatchedChannel = false
    private var hadRegularEntry = false
    private var inEntry = false
    private var text = ""
    private var videoId: String?
    private var channelId: String?
    private var title: String?
    private var published: String?
    private var author: String?
    private var views: Int?
    private var isShort = false
    /// One per feed, not per entry: creating a formatter costs more than parsing a date with it.
    private let dates = ISO8601DateFormatter()

    init(expectedChannelId: String?) {
        self.expectedChannelId = expectedChannelId
    }

    /// An empty channel or one with only Shorts is valid. An error page or a feed where every
    /// regular entry is unreadable should leave the last successful response in the cache.
    var isValidFeed: Bool {
        root == "feed" && !mismatchedChannel && (!hadRegularEntry || !videos.isEmpty)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes attributeDict: [String: String]) {
        if root == nil { root = elementName }
        text = ""
        if elementName == "entry" {
            inEntry = true
            videoId = nil; channelId = nil; title = nil; published = nil; author = nil; views = nil; isShort = false
        }
        guard inEntry else { return }
        switch elementName {
        case "link" where attributeDict["href"]?.contains("/shorts/") == true:
            isShort = true
        case "media:statistics":
            views = attributeDict["views"].flatMap { Int($0) }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(decoding: CDATABlock, as: UTF8.self)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if elementName == "yt:channelId", let expectedChannelId {
            // YouTube can omit "UC" in the feed header. Entries must still carry the full ID.
            let matchesBareHeader = !inEntry && "UC" + value == expectedChannelId
            if value != expectedChannelId && !matchesBareHeader { mismatchedChannel = true }
        }
        guard inEntry else { return }
        switch elementName {
        case "entry": finishEntry(); inEntry = false
        case "yt:videoId": videoId = value
        case "yt:channelId": channelId = value
        case "title": title = value
        case "published": published = value
        case "name": author = value
        default: break
        }
    }

    private func finishEntry() {
        guard !isShort else { return }
        hadRegularEntry = true
        guard let videoId, VideoID.isValid(videoId),
              let channelId, ChannelID.isValid(channelId),
              let title, !title.isEmpty,
              let published, let publishedAt = dates.date(from: published) else { return }
        videos.append(FeedVideo(videoId: videoId, channelId: channelId, channelName: author ?? "",
                                title: title, publishedAt: publishedAt, views: views))
    }
}

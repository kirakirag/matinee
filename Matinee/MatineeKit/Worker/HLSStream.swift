import Foundation

/// A video's stream for AVPlayer (the iOS app), from the worker's `hls` op: YouTube's HLS master playlist, which
/// carries every quality and audio language, and a single-file stream with video and audio for when there is none.
public struct HLSStream: Sendable, Codable, Equatable {
    public var hlsURL: URL?
    public var progressiveURL: URL?
    /// When the URLs stop working (~6 h after resolving).
    public var expire: Date
    /// Heights in the playlist, highest first.
    public var qualities: [Int]
    /// Streams answer 403 until this moment (YouTube's pre-roll ad wait); nil when there is no wait.
    public var availableAt: Date?
    /// The JS-challenge provider's name when it ran for this request.
    public var jsc: String?
    public var title: String?
    public var channel: String?
    public var channelId: String?
    /// Length in seconds.
    public var duration: Double?
    public var subtitles: [SubtitleTrack]

    private enum CodingKeys: String, CodingKey {
        case hlsURL = "hls_url", progressiveURL = "progressive_url", expire, qualities, availableAt = "available_at", jsc,
             title, channel, channelId = "channel_id", duration, subtitles
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hlsURL = try c.decodeIfPresent(URL.self, forKey: .hlsURL)
        progressiveURL = try c.decodeIfPresent(URL.self, forKey: .progressiveURL)
        guard hlsURL != nil || progressiveURL != nil else {
            throw DecodingError.dataCorruptedError(forKey: .hlsURL, in: c, debugDescription: "no stream")
        }
        expire = Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .expire))
        qualities = try c.decodeIfPresent([Int].self, forKey: .qualities) ?? []
        let available = try c.decodeIfPresent(Double.self, forKey: .availableAt) ?? 0
        availableAt = available > 0 ? Date(timeIntervalSince1970: available) : nil
        jsc = try c.decodeIfPresent(String.self, forKey: .jsc)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? nil
        channel = (try? c.decodeIfPresent(String.self, forKey: .channel)) ?? nil
        channelId = (try? c.decodeIfPresent(String.self, forKey: .channelId)) ?? nil
        duration = (try? c.decodeIfPresent(Double.self, forKey: .duration)) ?? nil
        subtitles = ((try? c.decodeIfPresent([Lenient<SubtitleTrack>].self, forKey: .subtitles)) ?? nil)?.compactMap(\.value) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(hlsURL, forKey: .hlsURL)
        try c.encodeIfPresent(progressiveURL, forKey: .progressiveURL)
        try c.encode(expire.timeIntervalSince1970, forKey: .expire)
        try c.encode(qualities, forKey: .qualities)
        try c.encode(availableAt?.timeIntervalSince1970 ?? 0, forKey: .availableAt)
        try c.encodeIfPresent(jsc, forKey: .jsc)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(channel, forKey: .channel)
        try c.encodeIfPresent(channelId, forKey: .channelId)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encode(subtitles, forKey: .subtitles)
    }
}

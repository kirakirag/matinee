import Foundation

/// Reads the YouTube watch history from a Google Takeout export (YouTube and YouTube Music → history →
/// watch-history.json, JSON format). Only YouTube watches with a video link are kept: no ads ("From Google Ads"),
/// removed videos or YouTube Music; one entry per video, at its latest watch, newest first.
/// They feed For You's profile without entering History.
public enum TakeoutHistory {
    public struct NotTakeout: Error {}

    public static func parse(_ data: Data) throws -> [HistoryEntry] {
        guard let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              items.isEmpty || items.contains(where: { $0["header"] is String && $0["time"] is String })
        else { throw NotTakeout() }
        let seconds = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var latest: [String: HistoryEntry] = [:]
        for item in items {
            guard item["header"] as? String == "YouTube",
                  !((item["details"] as? [[String: Any]])?.contains { ($0["name"] as? String)?.contains("Ads") == true } ?? false),
                  let link = (item["titleUrl"] as? String).flatMap(URLComponents.init(string:)),
                  let scheme = link.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  let host = link.host?.lowercased(), ["youtube.com", "www.youtube.com", "m.youtube.com"].contains(host),
                  link.path == "/watch",
                  let id = link.queryItems?.first(where: { $0.name == "v" })?.value, VideoID.isValid(id),
                  let timestamp = item["time"] as? String,
                  let time = fractional.date(from: timestamp) ?? seconds.date(from: timestamp) else { continue }
            if let seen = latest[id], seen.watchedAt >= time { continue }
            var title = item["title"] as? String ?? ""
            if title.hasPrefix("Watched ") { title.removeFirst("Watched ".count) }
            let channel = (item["subtitles"] as? [[String: Any]])?.first
            let channelId = (channel?["url"] as? String).flatMap { URL(string: $0)?.lastPathComponent }.flatMap {
                ChannelID.isValid($0) ? $0 : nil
            }
            latest[id] = HistoryEntry(videoId: id, title: title, channelId: channelId,
                                      channelName: channel?["name"] as? String ?? "", lengthSeconds: nil,
                                      publishedAt: nil, watchedAt: time, positionSeconds: 0)
        }
        return latest.values.sorted { $0.watchedAt > $1.watchedAt }
    }
}

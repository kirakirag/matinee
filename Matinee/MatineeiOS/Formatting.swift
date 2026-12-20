import Foundation

enum Formatters {
    static func duration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, sec)
        }
        return String(format: "%d:%02d", m, sec)
    }

    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        return duration(Int(seconds.rounded(.down)))
    }

    static func views(_ count: Int) -> String {
        if count >= 1_000_000_000 {
            return String(format: "%.1fB views", Double(count) / 1_000_000_000).replacingOccurrences(of: ".0B", with: "B")
        }
        if count >= 1_000_000 {
            return String(format: "%.1fM views", Double(count) / 1_000_000).replacingOccurrences(of: ".0M", with: "M")
        }
        if count >= 1_000 {
            return String(format: "%.1fK views", Double(count) / 1_000).replacingOccurrences(of: ".0K", with: "K")
        }
        return count == 1 ? "1 view" : "\(count) views"
    }

    static func count(_ n: Int, singular: String, plural: String) -> String {
        "\(n) \(n == 1 ? singular : plural)"
    }
}

import Foundation

/// YouTube's bot check follows the connection, and more requests can prolong it. For 12 hours after one, also across
/// launches, only what the user opens is requested: no prefetching, For You, Up next or playlist lookups.
public struct BackgroundPause: Sendable {
    public static let shared = BackgroundPause(defaults: .standard)
    static let duration: TimeInterval = 12 * 3600
    private static let key = "lastBotCheck"

    nonisolated(unsafe) private let defaults: UserDefaults   // thread-safe, but not marked Sendable
    private let now: @Sendable () -> Date

    init(defaults: UserDefaults, now: @escaping @Sendable () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
    }

    public var isActive: Bool {
        guard let last = defaults.object(forKey: Self.key) as? Date else { return false }
        return now().timeIntervalSince(last) < Self.duration
    }

    func begin() { defaults.set(now(), forKey: Self.key) }

    static func isBotCheck(_ error: String) -> Bool { error.contains("not a bot") || error.contains("HTTP Error 429") }
}

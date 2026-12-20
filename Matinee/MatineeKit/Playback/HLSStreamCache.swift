import Foundation
import Synchronization

/// Persistent cache for resolved `HLSStream` values, avoiding repeat yt-dlp calls until a stream nears expiry.
/// Stored separately from `Store.resolved_stream` (which holds the Mac's `Resolved` format) so the DB schema stays shared.
public final class HLSStreamCache: Sendable {
    private static let expiryMargin: TimeInterval = 60
    private static let maxEntries = 200

    private struct State: Sendable {
        var entries: [String: HLSStream] = [:]
        var loaded = false
        var saveQueued = false
    }

    private let fileURL: URL
    private let state = Mutex(State())
    private let saveQueue: DispatchQueue

    public convenience init(directory: URL = URL.cachesDirectory.appending(path: "HLSStreamCache", directoryHint: .isDirectory)) {
        self.init(directory: directory, saveQueue: DispatchQueue(label: "local.kirakirag.matinee.ios.hlscache", qos: .utility))
    }

    init(directory: URL, saveQueue: DispatchQueue) {
        self.fileURL = directory.appending(path: "streams.json")
        self.saveQueue = saveQueue
    }

    /// Loads persisted entries off the main thread; expired rows are dropped on load.
    public func load() {
        let now = Date.now
        let loaded: [String: HLSStream]
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: HLSStream].self, from: data) {
            loaded = decoded.filter { VideoID.isValid($0.key) && $0.value.expire.timeIntervalSince(now) > Self.expiryMargin }
        } else {
            loaded = [:]
        }
        state.withLock { s in
            guard !s.loaded else { return }
            s.entries.merge(loaded) { current, _ in current }
            s.loaded = true
        }
    }

    public func get(_ videoId: String, now: Date = .now) -> HLSStream? {
        guard VideoID.isValid(videoId) else { return nil }
        return state.withLock { s in
            guard let entry = s.entries[videoId] else { return nil }
            if entry.expire.timeIntervalSince(now) <= Self.expiryMargin {
                s.entries.removeValue(forKey: videoId)
                return nil
            }
            return entry
        }
    }

    public func set(_ stream: HLSStream, for videoId: String, now: Date = .now) {
        guard VideoID.isValid(videoId), stream.expire.timeIntervalSince(now) > Self.expiryMargin else { return }
        state.withLock { s in
            s.entries[videoId] = stream
            s.entries = s.entries.filter { $0.value.expire.timeIntervalSince(now) > Self.expiryMargin }
            if s.entries.count > Self.maxEntries {
                let dropCount = s.entries.count - Self.maxEntries
                let oldest = s.entries.sorted { $0.value.expire < $1.value.expire }.prefix(dropCount).map(\.key)
                for k in oldest { s.entries.removeValue(forKey: k) }
            }
            scheduleSave(&s)
        }
    }

    public func remove(_ videoId: String) {
        state.withLock { s in
            if s.entries.removeValue(forKey: videoId) != nil { scheduleSave(&s) }
        }
    }

    /// Enqueue under the same lock as the edit and take the latest snapshot on the serial queue.
    /// A concurrent removal must never be followed on disk by a stale, earlier insertion.
    private func scheduleSave(_ current: inout State) {
        guard !current.saveQueued else { return }
        current.saveQueued = true
        let url = fileURL
        saveQueue.async { [self] in
            let snapshot = state.withLock { s in
                s.saveQueued = false
                return s.entries
            }
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}

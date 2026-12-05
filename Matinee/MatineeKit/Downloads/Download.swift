import Foundation

/// A video saved, or being saved, for offline viewing.
public struct Download: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable { case queued, downloading, done, failed(String) }

    public let videoId: String
    public var title: String
    public var channelName: String
    public var channelId: String?
    public var lengthSeconds: Int?
    public var state: State
    public var bytes: Int?
    public let addedAt: Date
    public var id: String { videoId }

    public init(videoId: String, title: String, channelName: String, channelId: String?, lengthSeconds: Int?,
                state: State, bytes: Int?, addedAt: Date) {
        self.videoId = videoId
        self.title = title
        self.channelName = channelName
        self.channelId = channelId
        self.lengthSeconds = lengthSeconds
        self.state = state
        self.bytes = bytes
        self.addedAt = addedAt
    }
}

public enum DownloadQueue {
    /// After a launch nothing is downloading yet: rows left `downloading` by a quit or crash go back to the queue
    /// (yt-dlp resumes their `.part` files).
    public static func requeueInterrupted(_ downloads: [Download]) -> [Download] {
        downloads.map { d in
            var d = d
            if d.state == .downloading { d.state = .queued }
            return d
        }
    }
}

public enum DownloadFiles {
    /// `~/Movies/Matinee` in the real home folder: the sandbox's Movies entitlement covers it, and the container's own
    /// Movies folder would hide the files from Finder.
    public static let directory: URL = {
        let home = getpwuid(getuid())?.pointee.pw_dir.map { String(cString: $0) } ?? NSHomeDirectory()
        return URL(filePath: home, directoryHint: .isDirectory).appending(path: "Movies/Matinee", directoryHint: .isDirectory)
    }()

    public static func file(videoId: String) -> URL { directory.appending(path: "\(videoId).mp4") }

    /// Deletes the video's file and every partial one (`<id>.mp4.part`, `<id>.f137.mp4`, …).
    public static func removeAll(videoId: String, in dir: URL) throws {
        guard VideoID.isValid(videoId) else { throw WorkerError.invalidID }
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasPrefix(videoId + ".") {
            try FileManager.default.removeItem(at: dir.appending(path: name))
        }
    }
}

/// Settings' "Downloads limit" and the two ways a saved video leaves the disk on its own.
public enum DownloadCache {
    /// The slider's stops in GB; 0 is no limit.
    public static let limits = [5, 16, 32, 0]

    /// Watched to the end: past the last 15 s (the credits), or the last tenth of a short video.
    public static func isFinished(position: Double, length: Int?) -> Bool {
        guard let length, length > 0 else { return false }
        return position >= max(Double(length) - 15, Double(length) * 0.9)
    }

    /// A finished download as eviction sees it: its size on disk and when it was last added or played.
    public struct Entry: Sendable, Equatable {
        public let videoId: String
        public let bytes: Int64
        public let lastUsed: Date
        public init(videoId: String, bytes: Int64, lastUsed: Date) {
            self.videoId = videoId
            self.bytes = bytes
            self.lastUsed = lastUsed
        }
    }

    /// The downloads to delete, least recently used first, until the rest fit in `limitGB` (0: none). `keep` (the one
    /// playing, the one just saved) is never deleted, even when it alone is over the limit.
    public static func evictions(_ entries: [Entry], limitGB: Int, keep: Set<String>) -> [String] {
        guard limitGB > 0 else { return [] }
        let limit = Int64(limitGB) * 1_000_000_000
        var total = entries.reduce(0) { $0 + $1.bytes }
        var out: [String] = []
        for e in entries.sorted(by: { $0.lastUsed < $1.lastUsed }) where total > limit && !keep.contains(e.videoId) {
            total -= e.bytes
            out.append(e.videoId)
        }
        return out
    }
}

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
    /// Only the sound is saved, as `<id>.m4a`.
    public var soundOnly: Bool
    public var id: String { videoId }

    public init(videoId: String, title: String, channelName: String, channelId: String?, lengthSeconds: Int?,
                state: State, bytes: Int?, addedAt: Date, soundOnly: Bool = false) {
        self.videoId = videoId
        self.title = title
        self.channelName = channelName
        self.channelId = channelId
        self.lengthSeconds = lengthSeconds
        self.state = state
        self.bytes = bytes
        self.addedAt = addedAt
        self.soundOnly = soundOnly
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

    public static func file(videoId: String, soundOnly: Bool = false, in dir: URL = directory) -> URL {
        dir.appending(path: "\(videoId).\(soundOnly ? "m4a" : "mp4")")
    }

    /// The Movies folder is user-visible. Only remove regular files with a name Matinee generates.
    public static func removeAll(videoId: String, in dir: URL) throws {
        guard VideoID.isValid(videoId) else { throw WorkerError.invalidID }
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey])
        } catch CocoaError.fileReadNoSuchFile {
            return  // The user removed the whole folder.
        }
        for file in files where file.lastPathComponent.hasPrefix(videoId + ".") {
            let suffix = file.lastPathComponent.dropFirst(videoId.count + 1)
            guard isDownloadFile(suffix), try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            try FileManager.default.removeItem(at: file)
        }
    }

    private static func isDownloadFile(_ suffix: Substring) -> Bool {
        if ["mp4", "m4a", "subtitles.json", "video.mp4", "audio.m4a"].contains(suffix) { return true }
        if suffix.wholeMatch(of: /(?:video|audio)\.(?:part|resume)/) != nil { return true }
        if suffix.wholeMatch(of: /[\p{L}\p{N}-]{1,35}(?:\.auto)?\.srt/) != nil { return true }
        // Keep these media and fragment suffixes in sync with PARTIAL_RE in matinee_worker.py.
        return suffix.wholeMatch(of: /(?:f[0-9]+(?:-[0-9]+)?\.|temp\.)(?:mp4|webm|m4a|m4v|opus|mkv)/) != nil ||
            suffix.wholeMatch(of: /(?:f[0-9]+(?:-[0-9]+)?\.)?(?:mp4|webm|m4a|m4v|opus|mkv)\.(?:part(?:-Frag[0-9]+(?:\.part)?)?|ytdl)/) != nil
    }
}

/// Settings' "Downloads limit" and the two ways a saved video leaves the disk on its own.
public enum DownloadCache {
    /// The slider's stops in GB; 0 is no limit.
    public static let limits = [5, 16, 32, 0]

    /// Settings uses decimal GB, the same units as the file size formatter.
    public static func byteLimit(_ limitGB: Int) -> Int64? {
        guard limitGB > 0 else { return nil }
        let (bytes, overflow) = Int64(limitGB).multipliedReportingOverflow(by: 1_000_000_000)
        return overflow ? nil : bytes
    }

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
    }

    /// The downloads to delete, least recently used first, until the rest fit in `limitGB` (0: none). `keep` (the one
    /// playing, the one just saved) is never deleted, even when it alone is over the limit.
    public static func evictions(_ entries: [Entry], limitGB: Int, keep: Set<String>) -> [String] {
        guard let limit = byteLimit(limitGB) else { return [] }
        let files = entries.filter { $0.bytes > 0 }
        var total = files.reduce(Int128(0)) { $0 + Int128($1.bytes) }
        guard total > limit else { return [] }
        var out: [String] = []
        for e in files.sorted(by: { ($0.lastUsed, $0.videoId) < ($1.lastUsed, $1.videoId) }) {
            if total <= limit { break }
            if keep.contains(e.videoId) { continue }
            total -= Int128(e.bytes)
            out.append(e.videoId)
        }
        return out
    }
}

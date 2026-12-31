import Foundation

public enum LocalCopy {
    /// A folder or an empty file left in Finder should fall back to streaming too.
    public static func file(for d: Download?, in dir: URL = DownloadFiles.directory) -> URL? {
        guard let d, d.state == .done, VideoID.isValid(d.videoId) else { return nil }
        let url = DownloadFiles.file(videoId: d.videoId, soundOnly: d.soundOnly, in: dir)
        return (fileSize(url) ?? 0) > 0 ? url : nil
    }

    public static func fileSize(_ url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else { return nil }
        return Int64(size)
    }
}

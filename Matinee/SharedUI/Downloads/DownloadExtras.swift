import Foundation
import MatineeKit

/// Save optional extras after the video is playable, outside the two download slots.
@MainActor final class DownloadExtras {
    private let directory: URL
    private let sponsorBlock: SponsorBlockService?
    private var tasks: [String: Task<Void, Never>] = [:]

    init(directory: URL, sponsorBlock: SponsorBlockService?) {
        self.directory = directory
        self.sponsorBlock = sponsorBlock
    }

    func save(_ videoId: String, tracks: [SubtitleTrack]) {
        cancel(videoId)
        tasks[videoId] = Task {
            _ = await sponsorBlock?.segments(for: videoId)
            guard !Task.isCancelled else { return }
            if !tracks.isEmpty {
                await SubtitleStore(directory: directory).save(videoId: videoId, tracks: tracks, in: directory)
            }
            if !Task.isCancelled { tasks[videoId] = nil }
        }
    }

    func cancel(_ videoId: String) {
        tasks.removeValue(forKey: videoId)?.cancel()
    }
}

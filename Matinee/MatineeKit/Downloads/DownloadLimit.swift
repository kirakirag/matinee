import Foundation

/// Shares the storage limit across both apps. The directory can be large on Mac and can change in Finder.
@MainActor public final class DownloadLimit {
    private let store: Store
    private let directory: URL
    private let playing: () -> String?
    private let remove: ([String], String) -> Void
    private var limitGB = UserDefaults.standard.integer(forKey: "downloadLimitGB")
    private var observer: NSObjectProtocol?
    private var measurement: Task<Void, Never>?
    private var removedDuringScan: Set<String> = []

    public init(store: Store, directory: URL, playing: @escaping () -> String?,
                remove: @escaping ([String], String) -> Void) {
        self.store = store
        self.directory = directory
        self.playing = playing
        self.remove = remove
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                                           object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                let limit = UserDefaults.standard.integer(forKey: "downloadLimitGB")
                guard let self, self.limitGB != limit else { return }
                self.limitGB = limit
                self.enforce()
            }
        }
    }

    isolated deinit {
        measurement?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Ignore stale sizes without abandoning the limit check for the other downloads.
    public func removed(_ videoId: String) {
        if measurement != nil { removedDuringScan.insert(videoId) }
    }

    public func enforce(saved: String? = nil) {
        measurement?.cancel()
        measurement = nil
        removedDuringScan.removeAll()
        guard limitGB > 0 else { return }
        measurement = Task { [weak self, store, directory] in
            let entries = try? await Self.measure(store: store, in: directory)
            guard !Task.isCancelled, let self else { return }
            self.measurement = nil
            guard let entries else { return }
            let keep = Set([saved, self.playing()].compactMap { $0 })
            let remaining = entries.filter { !self.removedDuringScan.contains($0.videoId) }
            let ids = DownloadCache.evictions(remaining, limitGB: self.limitGB, keep: keep)
            guard !ids.isEmpty else { return }
            let count = ids.count == 1 ? "1 download" : "\(ids.count) downloads"
            self.remove(ids, "Deleted \(count) to stay under \(self.limitGB) GB")
        }
    }

    @concurrent static func measure(store: Store, in directory: URL) async throws -> [DownloadCache.Entry] {
        try store.downloadLastUses().compactMap { id, soundOnly, lastUsed in
            try Task.checkCancellation()
            guard VideoID.isValid(id) else { return nil }
            let file = DownloadFiles.file(videoId: id, soundOnly: soundOnly, in: directory)
            guard let size = LocalCopy.fileSize(file), size > 0 else { return nil }
            return DownloadCache.Entry(videoId: id, bytes: size, lastUsed: lastUsed)
        }
    }
}

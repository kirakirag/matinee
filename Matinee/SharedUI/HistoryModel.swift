import Foundation
import MatineeKit
import Observation

struct HistoryItem: Identifiable, Equatable {
    let entry: HistoryEntry
    let title: String
    let thumbnail: URL?
    var id: String { entry.id }

    var progress: Double? {
        guard entry.positionSeconds > 0, let length = entry.lengthSeconds, length > 0 else { return nil }
        return min(entry.positionSeconds / Double(length), 1)
    }
}

/// One history list per window on Mac, one for the iOS app. The original title remains searchable
/// even when a DeArrow title is displayed.
@MainActor @Observable final class HistoryModel {
    private static let dearrowLimit = 200

    private let store: Store
    private let dearrow: DeArrowService
    private let keepUndoStack: Bool
    private let writes = StoreWrites()
    private let onContent: ((Int) -> Void)?
    @ObservationIgnored var onError: ((String) -> Void)?
    @ObservationIgnored private var loadNumber = 0
    @ObservationIgnored private var brandingTask: Task<Void, Never>?
    @ObservationIgnored private var undoTask: Task<Void, Never>?

    var query = "" { didSet { filter() } }
    private(set) var items: [HistoryItem] = []
    private(set) var shown: [HistoryItem] = []
    private(set) var isLoaded = false
    var recentlyRemoved: HistoryEntry? { removed.last }

    private var entries: [HistoryEntry] = []
    private var removed: [HistoryEntry] = []
    private var branding: [String: Branding] = [:]
    private var brandingTried: Set<String> = []

    init(store: Store, dearrow: DeArrowService, keepUndoStack: Bool = false, onContent: ((Int) -> Void)? = nil) {
        self.store = store
        self.dearrow = dearrow
        self.keepUndoStack = keepUndoStack
        self.onContent = onContent
    }

    func reload() async {
        loadNumber += 1
        let number = loadNumber
        do {
            let saved = try await writes.read { [store] in try store.history() }
            guard number == loadNumber, !Task.isCancelled else { return }
            entries = saved
            isLoaded = true
            rebuild()
            brandingTask?.cancel()
            brandingTask = Task { await applyBranding() }
        } catch {
            guard number == loadNumber, !Task.isCancelled else { return }
            isLoaded = true
            onError?("Couldn't load history: \(error.localizedDescription)")
        }
    }

    func entry(for videoId: String) async -> HistoryEntry? {
        try? await writes.read { [store] in try store.historyEntry(videoId: videoId) }
    }

    /// iOS playback saves and edits use one queue, so closing the player and immediately reopening
    /// the video reads its most recent position.
    func record(_ entry: HistoryEntry) {
        writes.submit({ [store] in try store.recordPlayback(entry) }, completion: handleWrite)
    }

    func remove(_ item: HistoryItem) {
        let entry = item.entry
        guard let index = entries.firstIndex(where: { $0.videoId == entry.videoId }) else { return }
        entries.remove(at: index)
        rebuild()
        if !keepUndoStack {
            dismissUndo()
            undoTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { self?.removed.removeAll() }
            }
        }
        removed.append(entry)
        let now = Date.now
        writes.submit({ [store] in try store.deleteHistory(videoId: entry.id, at: now) }, completion: handleWrite)
    }

    @discardableResult
    func undoRemove() -> HistoryEntry? {
        undoTask?.cancel()
        guard let entry = removed.popLast() else { return nil }
        if !entries.contains(where: { $0.id == entry.id }) {
            let index = entries.firstIndex { $0.watchedAt < entry.watchedAt } ?? entries.endIndex
            entries.insert(entry, at: index)
            rebuild()
        }
        writes.submit({ [store] in try store.upsert([entry]) }) { [self] result in
            handleWrite(result)
            if case .success = result, writes.isIdle { Task { await reload() } }
        }
        return entry
    }

    func dismissUndo() {
        undoTask?.cancel()
        removed.removeAll()
    }

    private func handleWrite(_ result: Result<Void, Error>) {
        if case .failure(let error) = result {
            onError?("Couldn't save history: \(error.localizedDescription)")
            Task { await reload() }
        }
    }

    func rebuild() {
        let defaults = UserDefaults.standard
        let useTitles = defaults.object(forKey: "dearrowTitles") as? Bool ?? true
        let useThumbnails = defaults.object(forKey: "dearrowThumbnails") as? Bool ?? true
        items = entries.map { entry in
            let b = branding[entry.videoId]
            let thumbnail = useThumbnails ? b?.thumbnailTime.flatMap { DeArrow.thumbnailURL(videoId: entry.videoId, time: $0) } : nil
            return HistoryItem(entry: entry, title: (useTitles ? b?.title : nil) ?? entry.title, thumbnail: thumbnail)
        }
        filter()
        onContent?(items.count)
    }

    private func filter() {
        let q = HistoryFilter.Query(query)
        shown = q.isEmpty ? items : items.filter { q.matches($0.entry.title, $0.title, $0.entry.channelName) }
    }

    private func applyBranding() async {
        let ids = entries.prefix(Self.dearrowLimit).map(\.videoId).filter { !brandingTried.contains($0) }
        guard !ids.isEmpty else { return }
        let cached = await Task.detached { [store] in (try? store.branding(videoIds: ids)) ?? [:] }.value
        guard !Task.isCancelled else { return }
        if !cached.isEmpty {
            branding.merge(cached.compactMapValues { c in
                c.title == nil && c.thumbnailTime == nil ? nil : Branding(title: c.title, thumbnailTime: c.thumbnailTime)
            }) { $1 }
            rebuild()
        }
        let fetched = await dearrow.branding(for: ids)
        guard !Task.isCancelled else { return }
        brandingTried.formUnion(ids)
        branding.merge(fetched) { $1 }
        rebuild()
    }
}

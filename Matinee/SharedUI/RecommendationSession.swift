import Foundation
import MatineeKit
import Observation

/// One For You profile per app. A sync or a manual refresh during a ranking schedules one more
/// pass. Ordinary visits share the running work, including any pending feedback writes.
@MainActor @Observable
final class RecommendationSession {
    private let store: Store
    private let writes = StoreWrites()
    private let undoDuration: Duration?
    private var undoable: [String] = []
    private(set) var dismissals: [Dismissal] = []
    var canUndo: Bool { !undoable.isEmpty }
    @ObservationIgnored var onError: ((String) -> Void)?
    @ObservationIgnored var onEdit: (() -> Void)?
    @ObservationIgnored private var undoTask: Task<Void, Never>?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var rankedStamp: [Double]?
    var isRunning: Bool { task?.isCancelled == false }

    init(store: Store, undoDuration: Duration? = nil) {
        self.store = store
        self.undoDuration = undoDuration
    }

    @discardableResult
    func load(force: Bool, rank: @escaping (RecommendationProfile) async -> Bool) -> Task<Void, Never> {
        if let task, !task.isCancelled {
            if force { refreshAgain = true }
            return task
        }
        let previous = task
        refreshAgain = force
        let work = Task {
            await previous?.value
            while !Task.isCancelled {
                let forced = refreshAgain
                refreshAgain = false
                do {
                    let stamp = try await writes.read { [store] in try store.profileStamp() }
                    if forced || stamp != rankedStamp {
                        let (profile, saved) = try await writes.read { [store] in
                            (try store.recommendationProfile(), try store.dismissals())
                        }
                        try Task.checkCancellation()
                        restore(saved)
                        let success = await rank(profile)
                        rankedStamp = success && !Task.isCancelled ? stamp : nil
                    }
                } catch {
                    if !Task.isCancelled { onError?("Couldn't load For You: \(error.localizedDescription)") }
                }
                guard refreshAgain else { break }
            }
            if !Task.isCancelled { task = nil }
        }
        task = work
        return work
    }

    func cancel() {
        task?.cancel()
        rankedStamp = nil
    }

    /// Sync can replace rows without changing the counts or dates in the profile stamp.
    func invalidate() {
        rankedStamp = nil
        if isRunning { refreshAgain = true }
    }

    func dismiss(_ entry: ListedEntry, hideChannel: Bool) {
        guard !dismissals.contains(where: { $0.videoId == entry.id }) else { return }
        let dismissal = Dismissal(videoId: entry.id, title: entry.title, channelId: entry.channelId,
                                  hidesChannel: hideChannel && entry.channelId?.isEmpty == false, at: .now)
        dismissals.insert(dismissal, at: 0)
        undoable.append(entry.id)
        writes.submit({ [store] in try store.dismiss(dismissal) }, completion: checkWrite)
        edited()
    }

    @discardableResult
    func undo() -> Bool {
        guard let id = undoable.popLast() else { return false }
        dismissals.removeAll { $0.videoId == id }
        let now = Date.now
        writes.submit({ [store] in try store.undoDismissal(videoId: id, at: now) }, completion: checkWrite)
        edited()
        return true
    }

    private func edited() {
        rankedStamp = nil
        onEdit?()
        undoTask?.cancel()
        guard let undoDuration, canUndo else { return }
        undoTask = Task { [weak self] in
            try? await Task.sleep(for: undoDuration)
            if !Task.isCancelled { self?.undoable.removeAll() }
        }
    }

    private func restore(_ saved: [Dismissal]) {
        dismissals = saved
        let hidden = Set(saved.map(\.videoId))
        undoable.removeAll { !hidden.contains($0) }
    }

    private func checkWrite(_ result: Result<Void, Error>) {
        guard case .failure(let error) = result else { return }
        onError?("Couldn't save For You feedback: \(error.localizedDescription)")
        Task {
            if let saved = try? await writes.read({ [store] in try store.dismissals() }) {
                restore(saved)
                onEdit?()
            }
        }
    }
}

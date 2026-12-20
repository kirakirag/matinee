import Foundation
import MatineeKit
import Observation

/// Subscribe buttons, channel lists and the feed all observe the same set of IDs.
@MainActor @Observable final class Subscriptions {
    private(set) var channels: [Channel] = []
    private(set) var ids: Set<String> = []
    private(set) var isLoaded = false
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onNotice: ((String) -> Void)?
    @ObservationIgnored var onError: ((String) -> Void)?
    @ObservationIgnored private var loadNumber = 0

    private let store: Store
    private let writes = StoreWrites()
    /// The Mac channel list keeps unsubscribed rows dimmed until the user leaves, so D can undo.
    private let keepUnsubscribed: Bool

    init(store: Store, keepUnsubscribed: Bool = false) {
        self.store = store
        self.keepUnsubscribed = keepUnsubscribed
    }

    func load() async {
        loadNumber += 1
        let number = loadNumber
        do {
            let saved = try await writes.read { [store] in try store.subscriptions() }
            guard number == loadNumber, !Task.isCancelled else { return }
            channels = saved
            ids = Set(saved.map(\.id))
            ChannelAvatars.shared.add(saved)
            isLoaded = true
        } catch {
            guard number == loadNumber, !Task.isCancelled else { return }
            (onError ?? onNotice)?("Couldn't load subscriptions: \(error.localizedDescription)")
        }
    }

    /// Re-read the stored list and refresh the feed after an import or sync.
    func reload() async {
        await load()
        onChange?()
    }

    func contains(_ id: String?) -> Bool { id.map(ids.contains) ?? false }

    func toggle(_ id: String?, name: String?, thumbnail: URL? = nil) {
        guard isLoaded, let id, ChannelID.isValid(id) else { return }
        if ids.contains(id) { return unsubscribe(id: id) }
        let prior = channels.first { $0.id == id }
        guard let name = name?.isEmpty == false ? name : prior?.name else { return }
        let channel = Channel(id: id, name: name, thumbnailURL: thumbnail ?? prior?.thumbnailURL, subscribedAt: .now)
        ids.insert(id)
        channels.removeAll { $0.id == id }
        let index = channels.firstIndex { $0.name.localizedCaseInsensitiveCompare(name) == .orderedDescending }
        channels.insert(channel, at: index ?? channels.count)
        ChannelAvatars.shared.add([channel])
        save("Subscribed to \(name)") { [store] in try store.upsert([channel]) }
    }

    func unsubscribe(id: String) {
        guard isLoaded, ids.remove(id) != nil else { return }
        let name = channels.first { $0.id == id }?.name ?? "the channel"
        if !keepUnsubscribed { prune() }
        let undoHint = keepUnsubscribed ? " · D to undo" : ""
        save("Unsubscribed from \(name)\(undoHint)") { [store] in try store.unsubscribe(channelId: id) }
    }

    func prune() {
        channels.removeAll { !ids.contains($0.id) }
    }

    private func save(_ notice: String, _ operation: @escaping @Sendable () throws -> Void) {
        writes.submit(operation) { [self] result in
            switch result {
            case .success:
                // A burst of edits needs just one feed refresh after the last write.
                guard writes.isIdle else { return }
                onNotice?(notice)
                onChange?()
            case .failure(let error):
                (onError ?? onNotice)?("Couldn't save subscriptions: \(error.localizedDescription)")
                Task { await reload() }
            }
        }
    }
}

/// Avatars for rows that are hosted outside the SwiftUI environment.
@MainActor @Observable final class ChannelAvatars {
    static let shared = ChannelAvatars()
    private(set) var urls: [String: URL] = [:]

    func add(_ channels: [Channel]) {
        for channel in channels {
            if let url = channel.thumbnailURL, urls[channel.id] != url { urls[channel.id] = url }
        }
    }
}

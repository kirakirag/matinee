import Foundation
import MatineeKit

/// Text and embeddings used for local ranking.
@MainActor final class RecommendationText {
    /// Top candidates whose descriptions are used when known.
    private static let described = 60
    /// Each description is a watch page, and many of those in a row look like a bot: per ranking, and per 24 hours.
    private nonisolated static let fetchLimit = 10, dailyLimit = 30
    private let store: Store
    var describe: (([String]) async throws -> [String: String])?

    init(store: Store) {
        self.store = store
    }

    /// Cached descriptions of the seeds and the top candidates, plus a few fetched for the rest.
    func descriptions(seeds: [String], ranked: [ListedEntry]) async throws -> [String: String] {
        let store = store
        let ids = seeds + ranked.prefix(Self.described).map(\.id)
        var (known, today) = await Task.detached {
            ((try? store.descriptions(ids: ids)) ?? [:],
             (try? store.descriptionCount(since: .now.addingTimeInterval(-86400))) ?? Self.dailyLimit)
        }.value
        try Task.checkCancellation()
        let missing = Array(ids.filter { known[$0] == nil }.prefix(max(0, min(Self.fetchLimit, Self.dailyLimit - today))))
        guard !missing.isEmpty, let describe else { return known }
        do {
            let fetched = try await describe(missing)
            known.merge(fetched) { $1 }
            await Task.detached { try? store.saveDescriptions(fetched, at: .now) }.value
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The worker failed or is paused: titles alone for these this time.
        }
        return known
    }

    /// e5 vectors by id, from the store when they were made from the same text, else embedded now and saved.
    func e5Vectors(titles: [String: String], descriptions: [String: String], embedder: E5Embedder) async throws
        -> [String: [Float]] {
        let store = store, ids = Array(titles.keys)
        let stored = await Task.detached { (try? store.e5Vectors(ids: ids)) ?? [:] }.value
        try Task.checkCancellation()
        var out: [String: [Float]] = [:]
        var todo: [(id: String, text: String)] = []
        for (id, title) in titles {
            let description = descriptions[id]
            if let s = stored[id], s.described || description == nil {
                out[id] = s.vector
            } else {
                let text = description.map { $0.isEmpty ? title : title + ". " + $0 } ?? title
                todo.append((id, "passage: " + text))
            }
        }
        guard !todo.isEmpty else { return out }
        let fresh = try await embedder.vectors(todo)
        out.merge(fresh) { $1 }
        let rows = fresh.map { (id: $0.key, described: descriptions[$0.key] != nil, vector: $0.value) }
        await Task.detached { try? store.saveE5Vectors(rows, at: .now) }.value
        return out
    }
}

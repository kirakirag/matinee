import Foundation
import MatineeKit

/// Text and embeddings used for local ranking. Throttling applies for the whole app session.
@MainActor final class RecommendationText {
    private static let descriptionBudget = 60
    private let store: Store
    private var descriptionsStopped = false
    var describe: (([String]) async throws -> (descriptions: [String: String], stopped: Bool))?

    init(store: Store) {
        self.store = store
    }

    /// Cached descriptions of `ids`, plus up to 60 fetched for the rest unless YouTube throttled this session.
    func descriptions(seeds: [String], ranked: [ListedEntry]) async throws -> [String: String] {
        let store = store
        let ids = seeds + ranked.prefix(Self.descriptionBudget).map(\.id)
        var known = await Task.detached { (try? store.descriptions(ids: ids)) ?? [:] }.value
        try Task.checkCancellation()
        let missing = Array(ids.filter { known[$0] == nil }.prefix(Self.descriptionBudget))
        guard !missing.isEmpty, !descriptionsStopped, let describe else { return known }
        do {
            let got = try await describe(missing)
            if got.stopped { descriptionsStopped = true }
            known.merge(got.descriptions) { $1 }
            let fetched = got.descriptions
            await Task.detached { try? store.saveDescriptions(fetched, at: .now) }.value
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The worker failed: titles alone for these this time.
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

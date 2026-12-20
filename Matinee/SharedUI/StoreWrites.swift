import Foundation

/// Keep optimistic edits in user order without doing SQLite work on the main actor.
@MainActor final class StoreWrites {
    private var last: Task<Void, Never>?
    private var revision = 0
    var isIdle: Bool { last == nil }

    func submit(_ operation: @escaping @Sendable () throws -> Void,
                completion: @escaping (Result<Void, Error>) -> Void) {
        let previous = last
        revision += 1
        let number = revision
        last = Task {
            await previous?.value
            let result = await Task.detached { Result { try operation() } }.value
            if number == revision { last = nil }
            completion(result)
        }
    }

    /// If another edit arrived while reading, retry after that write. Otherwise a simultaneous
    /// sync refresh could either overwrite an optimistic edit or disappear entirely.
    func read<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        while true {
            await wait()
            try Task.checkCancellation()
            let number = revision
            let result = await Task.detached { Result { try operation() } }.value
            if number == revision { return try result.get() }
        }
    }

    func wait() async {
        while let last { await last.value }
    }
}

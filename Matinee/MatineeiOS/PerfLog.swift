import Foundation
import os
import Synchronization

/// Lightweight signpost and info-level timing logger for launch and playback responsiveness.
nonisolated enum PerfLog {
    private static let log = Logger(subsystem: "local.kirakirag.matinee.ios", category: "perf")
    private static let signposter = OSSignposter(logger: log)
    private static let clock = ContinuousClock()
    private static let processStart = clock.now
    private static let didLogFirstContent = Mutex(false)

    static func ms(since start: ContinuousClock.Instant) -> Int {
        Int((clock.now - start) / .milliseconds(1))
    }

    static func sinceLaunchMs() -> Int {
        Int((clock.now - processStart) / .milliseconds(1))
    }

    static func mark(_ event: String, detail: String = "") {
        let elapsed = sinceLaunchMs()
        if detail.isEmpty {
            log.info("\(event, privacy: .public) +\(elapsed, privacy: .public)ms")
        } else {
            log.info("\(event, privacy: .public) +\(elapsed, privacy: .public)ms \(detail, privacy: .public)")
        }
    }

    static func markFirstContent(source: String, count: Int) {
        guard count > 0 else { return }
        let shouldLog = didLogFirstContent.withLock { flag in
            if flag { return false }
            flag = true
            return true
        }
        if shouldLog {
            mark("firstContent", detail: "source=\(source) rows=\(count)")
        }
    }

    static func span(_ name: StaticString) -> OSSignpostIntervalState {
        signposter.beginInterval(name)
    }

    static func end(_ name: StaticString, _ state: OSSignpostIntervalState, detail: String = "") {
        signposter.endInterval(name, state, "\(detail, privacy: .public)")
    }

    static func now() -> ContinuousClock.Instant { clock.now }
}

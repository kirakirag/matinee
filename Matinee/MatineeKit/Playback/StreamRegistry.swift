import Foundation

/// Maps the `matinee-yt://` URLs handed to mpv to the YouTube streams of the current load.
/// Holds only the latest load, so registering a new one forgets the previous one. Thread-safe.
public final class StreamRegistry: @unchecked Sendable {
    public static let scheme = "matinee-yt"
    /// Resolves the current load again.
    public typealias Renew = @Sendable () async -> Resolved?

    private let lock = NSLock()
    /// Guarded by `lock`.
    private var token = ""
    private var resolved: Resolved?
    private var lastFailure: String?
    private var renew: Renew = { nil }
    /// Resolves left for this load. Refusals often mean YouTube distrusts the connection, and more resolves end in its
    /// bot check, which stops every video.
    private var renewalsLeft = 0
    /// Every stream opened, kept until the registry goes: mpv can call a stream's cancel callback right after closing
    /// it, so mpv's own reference can't be the last. A closed stream is cancelled and holds no data.
    private var opened: [RangedStream] = []
    private let fetch: RangedStream.Fetch

    public init() { fetch = RangedStream.urlSession }

    /// `fetch` is what the streams fetch with, e.g. StreamWarmer's, which serves prefetched first bytes.
    public init(fetch: @escaping RangedStream.Fetch) { self.fetch = fetch }

    /// Replaces the previous load; returns the URLs to give mpv instead of the YouTube ones.
    public func register(_ r: Resolved, renew: @escaping Renew = { nil }) -> (video: String, audio: String?) {
        let t = UUID().uuidString
        lock.withLock {
            token = t
            resolved = r
            lastFailure = nil
            self.renew = renew
            renewalsLeft = 3
        }
        return ("\(Self.scheme)://v/\(t)", r.audioURL.map { _ in "\(Self.scheme)://a/\(t)" })
    }

    /// Forgets the current load, e.g. when a local file plays instead.
    public func clear() {
        lock.withLock {
            token = UUID().uuidString
            resolved = nil
            lastFailure = nil
        }
    }

    /// A new stream for a URL of the current load; nil for any other URL.
    public func open(_ uri: String) -> RangedStream? {
        lock.withLock { () -> RangedStream? in
            guard let resolved else { return nil }
            let url: URL?
            switch uri {
            case "\(Self.scheme)://v/\(token)": url = resolved.videoURL
            case "\(Self.scheme)://a/\(token)": url = resolved.audioURL
            default: url = nil
            }
            // A stream of an earlier load can still fail after the next load registered (mpv closes it later).
            let load = token
            guard let url else { return nil }
            let stream = RangedStream(url: url, headers: resolved.headers, fetch: fetch,
                                      renew: { [weak self] in await self?.renewed($0, load: load) },
                                      onFailure: { [weak self] in self?.failed($0, load: load) })
            opened.append(stream)
            return stream
        }
    }

    /// A fresh link to the file behind `url`. Video and audio expire together, so the second one asking gets the first's.
    private func renewed(_ url: URL, load: String) async -> RangedStream.Source? {
        guard var fresh = lock.withLock({ token == load ? resolved : nil }) else { return nil }
        if url == fresh.videoURL || url == fresh.audioURL {
            let renew = lock.withLock { () -> Renew? in
                renewalsLeft -= 1
                return renewalsLeft >= 0 ? self.renew : nil
            }
            guard let r = await renew?() else { return nil }
            fresh = r
            lock.withLock { if token == load { resolved = r } }
        }
        return [fresh.videoURL, fresh.audioURL].compactMap { $0 }.first { Self.fileID($0) == Self.fileID(url) }.map { ($0, fresh.headers) }
    }

    /// Format, size and modification time: the same in every link to the same file.
    private static func fileID(_ url: URL) -> [String?] {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        return ["itag", "clen", "lmt"].map { name in query?.first { $0.name == name }?.value }
    }

    /// The last fetch failure of the current load (e.g. "HTTP error 403"), which mpv's own error does not carry.
    public var failure: String? { lock.withLock { lastFailure } }

    private func failed(_ message: String?, load: String) { lock.withLock { if token == load { lastFailure = message } } }
}

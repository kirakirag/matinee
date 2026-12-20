import CryptoKit
import Foundation

/// A pinned Hugging Face model repository revision and the files needed to run it locally.
public struct ModelSpec: Sendable, Equatable {
    public let repo: String
    public let revision: String
    public let files: [String]
    /// Whether `config.json` must be rewritten from `qwen3_5_text` to `qwen3_5` for MLX's wrapped checkpoint loader.
    public let needsWrappedQwen35: Bool

    public init(repo: String, revision: String, files: [String], needsWrappedQwen35: Bool = false) {
        self.repo = repo
        self.revision = revision
        self.files = files
        self.needsWrappedQwen35 = needsWrappedQwen35
    }

    /// Folder name under Application Support/Models.
    public var folder: String {
        repo.replacingOccurrences(of: "/", with: "--") + "@" + revision.prefix(12)
    }
}

/// Config and filesystem helpers shared by macOS and iOS model managers.
public enum ModelConfig {
    /// Rewrites `config.json`'s `model_type` to `qwen3_5` so MLX loads wrapped `language_model.model.*` / `model.language_model.*` weights.
    public static func declareTextModel(in dir: URL) throws {
        let url = dir.appending(path: "config.json")
        guard var config = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else { return }
        config["model_type"] = "qwen3_5"
        try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]).write(to: url)
    }

    /// Reads `pad_token_id` from `config.json` (0 for `multilingual-e5-small`/BERT, 1 for `e5-base`/`e5-large`/XLM-RoBERTa).
    public static func padTokenId(in dir: URL, fallback: Int = 1) -> Int {
        let url = dir.appending(path: "config.json")
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = config["pad_token_id"] as? Int else {
            return fallback
        }
        return id
    }

    public static func size(of dir: URL) -> Int64 {
        guard let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } }
            .reduce(Int64(0)) { $0 + Int64($1) }
    }
}

/// One file of a pinned Hugging Face revision: its expected size and, for LFS files, SHA-256.
public struct HubFile: Sendable, Equatable {
    private static let chunk: Int64 = 64 << 20
    public let spec: ModelSpec
    public let path: String
    public let size: Int64
    public let sha256: String?

    public init(spec: ModelSpec, path: String, size: Int64, sha256: String?) {
        self.spec = spec
        self.path = path
        self.size = size
        self.sha256 = sha256
    }

    public static func session(wifiOnly: Bool) -> URLSession {
        let config = URLSessionConfiguration.default
        if wifiOnly {
            config.allowsExpensiveNetworkAccess = false
            config.allowsConstrainedNetworkAccess = false
        }
        // Wi-Fi only waits for Wi-Fi rather than failing on mobile data.
        config.waitsForConnectivity = wifiOnly
        return URLSession(configuration: config)
    }

    public static func list(_ spec: ModelSpec, session: URLSession = .shared) async throws -> [HubFile] {
        let url = URL(string: "https://huggingface.co/api/models/\(spec.repo)/tree/\(spec.revision)")!
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try parseTree(data, spec: spec)
    }

    public static func parseTree(_ data: Data, spec: ModelSpec) throws -> [HubFile] {
        struct Entry: Decodable {
            struct LFS: Decodable { let oid: String; let size: Int64 }
            let path: String
            let size: Int64
            let lfs: LFS?
        }
        let entries = Dictionary(try JSONDecoder().decode([Entry].self, from: data).map { ($0.path, $0) }) { a, _ in a }
        return try spec.files.map { name in
            guard let e = entries[name] else { throw URLError(.fileDoesNotExist) }
            return HubFile(spec: spec, path: name, size: e.lfs?.size ?? e.size, sha256: e.lfs?.oid)
        }
    }

    /// Downloads to `<name>.partial` (resuming where it stopped in 64 MB chunks), checks size and SHA-256, then moves into place.
    public func fetch(into dir: URL, session: URLSession = .shared,
                      progress: @escaping @Sendable (Int64) -> Void) async throws {
        let final = dir.appending(path: path)
        let partial = dir.appending(path: path + ".partial")
        let fm = FileManager.default
        if let have = try? final.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(have) == size {
            progress(size)
            return
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: partial.path) { fm.createFile(atPath: partial.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        var offset = Int64(try handle.seekToEnd())
        if offset > size {
            try handle.truncate(atOffset: 0)
            offset = 0
        }
        let url = URL(string: "https://huggingface.co/\(spec.repo)/resolve/\(spec.revision)/\(path)")!
        while offset < size {
            try Task.checkCancellation()
            let end = min(offset + Self.chunk, size) - 1
            var request = URLRequest(url: url)
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            // 206 with the requested range; a 200 (Range ignored) is accepted only for the full file from offset 0.
            let whole = status == 200 && offset == 0 && Int64(data.count) == size
            guard whole || (status == 206 && Int64(data.count) == end - offset + 1) else {
                throw URLError(.badServerResponse)
            }
            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            progress(offset)
        }
        try handle.close()
        guard offset == size else { throw URLError(.cannotDecodeContentData) }
        if let sha256, try await Self.digest(partial) != sha256 {
            try? fm.removeItem(at: partial)
            throw URLError(.cannotDecodeContentData)
        }
        _ = try? fm.removeItem(at: final)
        try fm.moveItem(at: partial, to: final)
    }

    public static func digest(_ url: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 1 << 24), !chunk.isEmpty { hasher.update(data: chunk) }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }
}

/// Pure guard deciding whether on-device local AI ranking (embedder or judge) may run right now.
public enum LocalInferencePolicy {
    public enum Reason: Equatable, Sendable {
        case disabled
        case modelsNotReady
        case videoPlaying
        case simulatorUnsupported
        case thermalState(ProcessInfo.ThermalState)
        case lowPowerMode
        case lowMemory(availableBytes: Int64, requiredBytes: Int64)

        public var message: String {
            switch self {
            case .disabled: "Local AI ranking is off."
            case .modelsNotReady: "Models aren't downloaded yet."
            case .videoPlaying: "Paused while a video is playing."
            case .simulatorUnsupported: "MLX doesn't run in the iOS Simulator; use a physical device."
            case .thermalState: "Paused while the device is warm."
            case .lowPowerMode: "Paused in Low Power Mode."
            case .lowMemory:
                "Skipped: not enough free memory. Closing other apps helps."
            }
        }
    }

    public enum Decision: Equatable, Sendable {
        case run
        case skip(Reason)
    }

    public static func evaluate(
        isEnabled: Bool,
        modelsReady: Bool,
        isPlayingVideo: Bool,
        isSimulator: Bool,
        thermalState: ProcessInfo.ThermalState,
        isLowPowerMode: Bool,
        availableMemoryBytes: Int64?,
        requiredMemoryBytes: Int64
    ) -> Decision {
        guard isEnabled else { return .skip(.disabled) }
        guard modelsReady else { return .skip(.modelsNotReady) }
        guard !isPlayingVideo else { return .skip(.videoPlaying) }
        guard !isSimulator else { return .skip(.simulatorUnsupported) }
        guard thermalState == .nominal || thermalState == .fair else { return .skip(.thermalState(thermalState)) }
        guard !isLowPowerMode else { return .skip(.lowPowerMode) }
        if let avail = availableMemoryBytes, avail < requiredMemoryBytes {
            return .skip(.lowMemory(availableBytes: avail, requiredBytes: requiredMemoryBytes))
        }
        return .run
    }
}

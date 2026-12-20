import Foundation
import Network
import MatineeKit
import MLX
import Observation
import os

/// Opt-in on-device models for iPhone/iPad For You ranking:
/// - `intfloat/multilingual-e5-small` (~488 MB, `model_type: "bert"`, `pad_token_id: 0`, 384-dim)
/// - `mlx-community/JevK5-chat-mlx-4bit` (~2.39 GB, 4-bit affine, group_size=64, `model_type: "qwen3_5_text"` → `"qwen3_5"`)
///
/// Reuses `ModelSpec`, `HubFile`, `ModelConfig`, and `LocalInferencePolicy` from `MatineeKit`,
/// plus `E5Embedder` and `JevJudge` from `Matinee/SharedAI`.
@MainActor @Observable
final class LocalModels {
    enum State: Equatable { case absent, downloading(Double), ready, failed(String) }

    /// Pinned Hugging Face revision for `intfloat/multilingual-e5-small` (470.64 MB weights + 17.08 MB tokenizer).
    static let e5 = ModelSpec(
        repo: "intfloat/multilingual-e5-small",
        revision: "614241f622f53c4eeff9890bdc4f31cfecc418b3",
        files: ["config.json", "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json",
                "model.safetensors"]
    )

    /// Pinned Hugging Face revision for `mlx-community/JevK5-chat-mlx-4bit` (2,367.24 MB weights + 19.99 MB tokenizer).
    static let judge = ModelSpec(
        repo: "mlx-community/JevK5-chat-mlx-4bit",
        revision: "a5a8e9e3d0eadea0ab4a8def2ec337d681b4ab82",
        files: ["config.json", "tokenizer.json", "tokenizer_config.json", "generation_config.json",
                "model.safetensors", "model.safetensors.index.json"],
        needsWrappedQwen35: true
    )

    /// Approximate total download size (~2.88 GB).
    static let approxTotalBytes: Int64 = 2_875_000_000

    /// Conservative available-RAM thresholds (`os_proc_available_memory()`) to avoid iOS jetsam kills.
    static let e5RequiredMemoryBytes: Int64 = 900 << 20      // 900 MB
    static let judgeRequiredMemoryBytes: Int64 = 3200 << 20  // 3.2 GB

    /// Opt-in on iOS (defaults to `false`).
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: "localModels")
    }

    /// Settings' "Use cellular data": off by default, so the 2.9 GB download waits for Wi-Fi.
    nonisolated static var allowsCellular: Bool {
        UserDefaults.standard.bool(forKey: "localModelsCellular")
    }

    /// Starts or resumes the download when the setting is on and the models aren't there; it runs in the background
    /// and waits for Wi-Fi unless cellular is allowed. Called at launch, on returning to the foreground and when the
    /// settings change.
    func downloadIfWanted() {
        guard Self.isEnabled, !Self.isSimulator else { return }
        switch state {
        case .absent, .failed: download()
        case .downloading, .ready: break
        }
    }

    /// The cellular setting changed: a running download restarts with the new network rule (partial files are kept).
    func networkRuleChanged() {
        guard case .downloading = state else { return downloadIfWanted() }
        cancel()
        download()
    }

    nonisolated static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    private(set) var state: State = .absent
    /// True while a download waits because only mobile data is available and cellular isn't allowed.
    private(set) var waitingForWiFi = false
    @ObservationIgnored private let path = NWPathMonitor()
    private(set) var bytesOnDisk: Int64 = 0
    /// Brief note shown in Settings when a guard skipped the last run (e.g. Simulator, Low Power Mode, RAM).
    var lastSkipReason: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored var onReady: (() -> Void)?
    @ObservationIgnored let root: URL

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Models", directoryHint: .isDirectory)) {
        self.root = root
        refresh()
    }

    func directory(_ spec: ModelSpec) -> URL {
        root.appending(path: spec.folder, directoryHint: .isDirectory)
    }

    static func policy(isPlayingVideo: Bool, modelsReady: Bool, requiredMemoryBytes: Int64) -> LocalInferencePolicy.Decision {
        let info = ProcessInfo.processInfo
        let available = Int64(os_proc_available_memory())
        return LocalInferencePolicy.evaluate(
            isEnabled: isEnabled,
            modelsReady: modelsReady,
            isPlayingVideo: isPlayingVideo,
            isSimulator: isSimulator,
            thermalState: info.thermalState,
            isLowPowerMode: info.isLowPowerModeEnabled,
            availableMemoryBytes: available > 0 ? available : nil,
            requiredMemoryBytes: requiredMemoryBytes
        )
    }

    /// Limits MLX's Metal buffer cache on iOS before a run so memory stays bounded.
    static func configureMemoryLimit() {
        #if !targetEnvironment(simulator)
        Memory.cacheLimit = 128 << 20
        #endif
    }

    static func clearGPUCache() {
        #if !targetEnvironment(simulator)
        Memory.clearCache()
        #endif
    }

    func download() {
        guard task == nil, state != .ready else { return }
        state = .downloading(0)
        let specs = [Self.e5, Self.judge]
        let dirs = specs.map(directory)
        let session = HubFile.session(wifiOnly: !Self.allowsCellular)   // ~2.9 GB: Wi-Fi unless cellular is allowed
        watchNetwork()
        task = Task {
            do {
                var plans: [Int: [HubFile]] = [:]
                for (i, spec) in specs.enumerated() {
                    plans[i] = try await HubFile.list(spec, session: session)
                }
                let total = plans.values.joined().reduce(Int64(0)) { $0 + $1.size }
                var done: Int64 = 0
                for (i, dir) in dirs.enumerated() {
                    for file in plans[i] ?? [] {
                        let before = done
                        try await file.fetch(into: dir, session: session) { got in
                            Task { @MainActor in
                                guard case .downloading = self.state else { return }
                                self.state = .downloading(Double(before + got) / Double(max(total, 1)))
                            }
                        }
                        done += file.size
                    }
                    if specs[i].needsWrappedQwen35 { try ModelConfig.declareTextModel(in: dir) }
                    try Data().write(to: dir.appending(path: ".complete"))
                }
                state = .ready
                lastSkipReason = nil
                onReady?()
            } catch is CancellationError {
                state = .absent
            } catch {
                state = Task.isCancelled ? .absent : .failed(Self.friendlyError(error))
            }
            task = nil
            waitingForWiFi = false
            bytesOnDisk = ModelConfig.size(of: root)
        }
    }

    /// Keeps `waitingForWiFi` current for Settings while a download runs.
    private func watchNetwork() {
        guard path.queue == nil else {
            let now = path.currentPath
            waitingForWiFi = now.status != .satisfied || (now.isExpensive && !Self.allowsCellular)
            return
        }
        path.pathUpdateHandler = { [weak self] path in
            let waiting = path.status != .satisfied || (path.isExpensive && !LocalModels.allowsCellular)
            Task { @MainActor in
                guard let self else { return }
                if case .downloading = self.state { self.waitingForWiFi = waiting } else { self.waitingForWiFi = false }
            }
        }
        path.start(queue: DispatchQueue(label: "LocalModels.network"))
    }

    func cancel() {
        task?.cancel()
        task = nil
        if case .downloading = state { state = .absent }
    }

    func delete() {
        cancel()
        try? FileManager.default.removeItem(at: root)
        lastSkipReason = nil
        refresh()
    }

    func refresh() {
        let complete = [Self.e5, Self.judge].allSatisfy {
            FileManager.default.fileExists(atPath: directory($0).appending(path: ".complete").path)
        }
        state = complete ? .ready : .absent
        bytesOnDisk = ModelConfig.size(of: root)
    }

    private static func friendlyError(_ error: any Error) -> String {
        if let urlError = error as? URLError, urlError.code == .notConnectedToInternet {
            return "Waiting for Wi-Fi to download models."
        }
        return error.localizedDescription
    }
}

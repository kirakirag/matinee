import Foundation
import MatineeKit
import MLX
import Observation
#if os(iOS)
import Network
#endif

/// The two models of "Local AI ranking", downloaded once from Hugging Face into Application Support/Models: e5 (titles
/// and descriptions → vectors) and JevK5 (the judge). Which ones, and when they may run, is each app's (`LocalModels+…`).
/// A model counts as present only when every file has its full size and, for the weights, its SHA-256, so an interrupted
/// download is never loaded; the next download resumes the partial file.
@MainActor @Observable
final class LocalModels {
    enum State: Equatable { case absent, downloading(Double), ready, failed(String) }

    private(set) var state: State = .absent
    private(set) var bytesOnDisk: Int64 = 0
    /// Why the last run was skipped, for iOS's Settings (e.g. Low Power Mode, too little memory).
    var lastSkipReason: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Set by the app: For You refines once the models arrive.
    @ObservationIgnored var onReady: (() -> Void)?
    @ObservationIgnored let root: URL
    #if os(iOS)
    /// A download is waiting because only mobile data is available and cellular isn't allowed.
    private(set) var waitingForWiFi = false
    @ObservationIgnored private let path = NWPathMonitor()
    #endif

    /// The iPhone's judge, 4-bit affine, ~2.39 GB (2,367.24 MB weights + 19.99 MB tokenizer); the Mac's self-test can check it.
    static let judge4bit = ModelSpec(
        repo: "mlx-community/JevK5-chat-mlx-4bit",
        revision: "a5a8e9e3d0eadea0ab4a8def2ec337d681b4ab82",
        files: ["config.json", "tokenizer.json", "tokenizer_config.json", "generation_config.json",
                "model.safetensors", "model.safetensors.index.json"],
        needsWrappedQwen35: true
    )

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Models", directoryHint: .isDirectory)) {
        self.root = root
        refresh()
    }

    func directory(_ spec: ModelSpec) -> URL { root.appending(path: spec.folder, directoryHint: .isDirectory) }

    static func clearGPUCache() {
        #if !targetEnvironment(simulator)
        Memory.clearCache()
        #endif
    }

    /// Downloads what's missing; a partial file carries on where it stopped.
    func download() {
        guard task == nil, state != .ready else { return }
        state = .downloading(0)
        let specs = [Self.e5, Self.judge], dirs = specs.map(directory), session = Self.downloadSession
        #if os(iOS)
        watchNetwork()
        #endif
        task = Task {
            do {
                var plans: [[HubFile]] = []
                for spec in specs { plans.append(try await HubFile.list(spec, session: session)) }
                let total = plans.joined().reduce(Int64(0)) { $0 + $1.size }
                var done: Int64 = 0
                for (i, dir) in dirs.enumerated() {
                    for file in plans[i] {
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
            } catch {
                state = Task.isCancelled || error is CancellationError ? .absent : .failed(Self.message(for: error))
            }
            task = nil
            #if os(iOS)
            waitingForWiFi = false
            #endif
            bytesOnDisk = ModelConfig.size(of: root)
        }
    }

    /// Stops a download; what arrived stays for next time.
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

    private func refresh() {
        let complete = [Self.e5, Self.judge].allSatisfy {
            FileManager.default.fileExists(atPath: directory($0).appending(path: ".complete").path)
        }
        state = complete ? .ready : .absent
        bytesOnDisk = ModelConfig.size(of: root)
    }

    #if os(iOS)
    /// Keeps `waitingForWiFi` current for Settings while a download runs.
    private func watchNetwork() {
        guard path.queue == nil else {
            waitingForWiFi = Self.isWaiting(path.currentPath)
            return
        }
        path.pathUpdateHandler = { [weak self] path in
            let waiting = Self.isWaiting(path)
            Task { @MainActor in
                guard let self else { return }
                if case .downloading = self.state { self.waitingForWiFi = waiting } else { self.waitingForWiFi = false }
            }
        }
        path.start(queue: DispatchQueue(label: "LocalModels.network"))
    }

    private nonisolated static func isWaiting(_ path: NWPath) -> Bool {
        path.status != .satisfied || (path.isExpensive && !allowsCellular)
    }
    #endif
}

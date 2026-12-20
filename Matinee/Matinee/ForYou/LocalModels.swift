import Foundation
import MatineeKit
import Observation

/// The two models of "Local AI ranking", downloaded once from Hugging Face into Application Support/Models:
/// multilingual-e5-large (titles and descriptions → vectors) and JevK5 (the judge). A model counts as present only
/// when every file has its full size and, for the weights, its SHA-256, so an interrupted download is never loaded;
/// the next download resumes the partial file.
///
/// The download logic (`ModelSpec`, `HubFile`, `ModelConfig`) lives in MatineeKit and the MLX runtime (`E5Embedder`,
/// `JevJudge`, `TransformersTokenizerLoader`) lives in `Matinee/SharedAI`, shared with the iOS app.
@MainActor @Observable
final class LocalModels {
    enum State: Equatable { case absent, downloading(Double), ready, failed(String) }

    typealias Spec = ModelSpec

    static let e5 = Spec(
        repo: "intfloat/multilingual-e5-large",
        revision: "3d7cfbdacd47fdda877c5cd8a79fbcc4f2a574f3",
        files: ["config.json", "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json",
                "model.safetensors"]
    )
    static let judge = Spec(
        repo: "alibiserikbay/JevK5",
        revision: "c4f7fdb3aeab5582336406e78d3bef11bf98833d",
        files: ["config.json", "tokenizer.json", "tokenizer_config.json", "generation_config.json",
                "model.safetensors"],
        needsWrappedQwen35: true
    )

    /// Settings' "Local AI ranking"; on by default, and only with "Up next and For You" on.
    static var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: "localModels") as? Bool ?? true) && ForYouModel.isEnabled
    }

    private(set) var state: State = .absent
    private(set) var bytesOnDisk: Int64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Set by the app: For You refines once the models arrive.
    @ObservationIgnored var onReady: (() -> Void)?
    @ObservationIgnored let root: URL

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Models", directoryHint: .isDirectory)) {
        self.root = root
        refresh()
    }

    func directory(_ spec: Spec) -> URL { root.appending(path: spec.folder, directoryHint: .isDirectory) }

    /// Downloads what's missing; a partial file carries on where it stopped.
    func download() {
        guard task == nil, state != .ready else { return }
        state = .downloading(0)
        let specs = [Self.e5, Self.judge], dirs = specs.map(directory)
        task = Task {
            do {
                var plans: [Int: [HubFile]] = [:]
                for (i, spec) in specs.enumerated() { plans[i] = try await HubFile.list(spec) }
                let total = plans.values.joined().reduce(Int64(0)) { $0 + $1.size }
                var done: Int64 = 0
                for (i, dir) in dirs.enumerated() {
                    for file in plans[i] ?? [] {
                        let before = done
                        try await file.fetch(into: dir) { got in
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
                onReady?()
            } catch is CancellationError {
                state = .absent
            } catch {
                state = Task.isCancelled ? .absent : .failed(error.localizedDescription)
            }
            task = nil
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
        refresh()
    }

    private func refresh() {
        let complete = [Self.e5, Self.judge].allSatisfy {
            FileManager.default.fileExists(atPath: directory($0).appending(path: ".complete").path)
        }
        state = complete ? .ready : .absent
        bytesOnDisk = ModelConfig.size(of: root)
    }

    nonisolated static func declareTextModel(in dir: URL) throws {
        try ModelConfig.declareTextModel(in: dir)
    }

    nonisolated static func size(of dir: URL) -> Int64 {
        ModelConfig.size(of: dir)
    }
}

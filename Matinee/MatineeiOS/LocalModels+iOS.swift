import Foundation
import MatineeKit
import os

/// Opt-in on-device models for iPhone/iPad For You ranking, small enough for a phone's memory.
extension LocalModels {
    /// 384-dim, ~488 MB (470.64 MB weights + 17.08 MB tokenizer).
    static let e5 = ModelSpec(
        repo: "intfloat/multilingual-e5-small",
        revision: "614241f622f53c4eeff9890bdc4f31cfecc418b3",
        files: ["config.json", "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json",
                "model.safetensors"]
    )
    static let judge = judge4bit
    static let batchSize = 16
    private static let log = Logger(subsystem: "local.kirakirag.matinee.ios", category: "ForYou")

    /// Opt-in on iOS (defaults to `false`).
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: "localModels") }

    /// Settings' "Use cellular data": off by default, so the 2.9 GB download waits for Wi-Fi.
    nonisolated static var allowsCellular: Bool { UserDefaults.standard.bool(forKey: "localModelsCellular") }

    static var downloadSession: URLSession { HubFile.session(wifiOnly: !allowsCellular) }

    static func message(for error: any Error) -> String {
        (error as? URLError)?.code == .notConnectedToInternet ? "Waiting for Wi-Fi to download models." : error.localizedDescription
    }

    nonisolated static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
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

    /// Never while a video plays, when the phone is hot or in Low Power Mode, or with too little memory free
    /// (`os_proc_available_memory()`; conservative, to avoid jetsam kills). Settings shows why.
    func mayRun(_ spec: ModelSpec, isPlaying: Bool) -> Bool {
        let info = ProcessInfo.processInfo, available = Int64(os_proc_available_memory())
        let decision = LocalInferencePolicy.evaluate(
            isEnabled: Self.isEnabled, modelsReady: state == .ready, isPlayingVideo: isPlaying, isSimulator: Self.isSimulator,
            thermalState: info.thermalState, isLowPowerMode: info.isLowPowerModeEnabled,
            availableMemoryBytes: available > 0 ? available : nil,
            requiredMemoryBytes: (spec == Self.judge ? 3200 : 900) << 20
        )
        guard case .skip(let reason) = decision else { return true }
        if Self.isEnabled, state == .ready {
            lastSkipReason = reason.message
            Self.log.info("refine skipped: \(reason.message, privacy: .public)")
        }
        return false
    }
}

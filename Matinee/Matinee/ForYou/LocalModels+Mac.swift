import Foundation
import MatineeKit

extension LocalModels {
    static let e5 = ModelSpec(
        repo: "intfloat/multilingual-e5-large",
        revision: "3d7cfbdacd47fdda877c5cd8a79fbcc4f2a574f3",
        files: ["config.json", "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json",
                "model.safetensors"]
    )
    static let judge = ModelSpec(
        repo: "alibiserikbay/JevK5",
        revision: "c4f7fdb3aeab5582336406e78d3bef11bf98833d",
        files: ["config.json", "tokenizer.json", "tokenizer_config.json", "generation_config.json",
                "model.safetensors"],
        needsWrappedQwen35: true
    )
    static let batchSize = 32

    /// Settings' "Local AI ranking"; on by default, and only with "Up next and For You" on.
    static var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: "localModels") as? Bool ?? true) && ForYouModel.isEnabled
    }

    static var downloadSession: URLSession { .shared }
    static func message(for error: any Error) -> String { error.localizedDescription }

    func mayRun(_ spec: ModelSpec, isPlaying: Bool) -> Bool { Self.isEnabled && state == .ready }
}

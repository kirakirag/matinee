import Foundation
import MatineeKit
import MLX
import MLXEmbedders
import MLXLLM
import MLXLMCommon
import Tokenizers

/// swift-transformers' tokenizer as MLX's: shared by macOS and iOS.
nonisolated struct TransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        Bridge(upstream: try await AutoTokenizer.from(modelFolder: directory))
    }

    private struct Bridge: MLXLMCommon.Tokenizer {
        let upstream: any Tokenizers.Tokenizer
        func encode(text: String, addSpecialTokens: Bool) -> [Int] {
            upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
        }
        func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
            upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
        }
        func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
        func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
        var bosToken: String? { upstream.bosToken }
        var eosToken: String? { upstream.eosToken }
        var unknownToken: String? { upstream.unknownToken }
        func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                               additionalContext: [String: any Sendable]?) throws -> [Int] {
            do {
                return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
            } catch Tokenizers.TokenizerError.missingChatTemplate {
                throw MLXLMCommon.TokenizerError.missingChatTemplate
            }
        }
    }
}

/// multilingual-e5 embedder (small/base/large): mean of the last hidden states over the real tokens, L2-normalised,
/// as sentence-transformers computes it. Texts start with "passage: ". Reads `pad_token_id` from `config.json`
/// (0 for `e5-small`/BERT, 1 for `e5-base`/`e5-large`/XLM-RoBERTa).
actor E5Embedder {
    private let directory: URL
    private let batchSize: Int
    private let padTokenId: Int
    private var container: EmbedderModelContainer?

    init(directory: URL, batchSize: Int = 32) {
        self.directory = directory
        self.batchSize = max(1, batchSize)
        self.padTokenId = ModelConfig.padTokenId(in: directory, fallback: 1)
        LocalAIMemory.limitCache()
    }

    func unload() {
        container = nil
        #if !targetEnvironment(simulator)
        Memory.clearCache()
        #endif
    }

    func vectors(_ texts: [(id: String, text: String)]) async throws -> [String: [Float]] {
        #if targetEnvironment(simulator)
        throw LocalAIRuntimeError.simulatorUnsupported
        #else
        if container == nil {
            container = try await EmbedderModelFactory.shared.loadContainer(
                from: directory,
                using: TransformersTokenizerLoader()
            )
        }
        guard let container else { return [:] }
        let pad = padTokenId
        var out: [String: [Float]] = [:]
        for start in stride(from: 0, to: texts.count, by: batchSize) {
            try Task.checkCancellation()
            let batch = Array(texts[start..<min(start + batchSize, texts.count)])
            let strings = batch.map(\.text)
            let vectors: [[Float]] = await container.perform { context in
                let encoded = strings.map { text -> [Int] in
                    let ids = context.tokenizer.encode(text: text, addSpecialTokens: true)
                    return ids.count <= 512 ? ids : Array(ids.prefix(511)) + [ids.last!]
                }
                let length = encoded.map(\.count).max() ?? 1
                let ids = MLXArray(encoded.flatMap { $0 + Array(repeating: pad, count: length - $0.count) }.map(Int32.init),
                                   [encoded.count, length])
                let mask = MLXArray(encoded.flatMap { Array(repeating: Int32(1), count: $0.count)
                    + Array(repeating: Int32(0), count: length - $0.count) }, [encoded.count, length])
                let hidden = context.model(ids, positionIds: nil, tokenTypeIds: MLXArray.zeros(like: ids),
                                           attentionMask: mask).hiddenStates!.asType(.float32)
                let m = mask.asType(.float32).expandedDimensions(axis: -1)
                let pooled = (hidden * m).sum(axis: 1) / m.sum(axis: 1)
                let normed = pooled / sqrt((pooled * pooled).sum(axis: -1, keepDims: true))
                eval(normed)
                return (0..<encoded.count).map { normed[$0].asArray(Float.self) }
            }
            for (item, v) in zip(batch, vectors) { out[item.id] = v }
        }
        return out
        #endif
    }
}

/// JevK5 judge: P(A: would watch) against B, as logit(A) − logit(B) where the answer starts.
/// The profile runs once; each candidate continues from a copy of the caches after it.
/// The model is loaded per run and released after it, followed by `Memory.clearCache()`.
actor JevJudge {
    private let directory: URL

    init(directory: URL) {
        self.directory = directory
        LocalAIMemory.limitCache()
    }

    func logits(profile: String, candidates: [(id: String, title: String, channel: String, seconds: Int?)])
        async throws -> [String: Double] {
        #if targetEnvironment(simulator)
        throw LocalAIRuntimeError.simulatorUnsupported
        #else
        guard !candidates.isEmpty else { return [:] }
        defer { Memory.clearCache() }   // also when cancelled
        return try await judge(profile: profile, candidates: candidates)
        #endif
    }

    #if !targetEnvironment(simulator)
    private func judge(profile: String, candidates: [(id: String, title: String, channel: String, seconds: Int?)])
        async throws -> [String: Double] {
        let container = try await LLMModelFactory.shared.loadContainer(
            from: directory,
            using: TransformersTokenizerLoader()
        )
        let prompts = candidates.map { c in
            (c.id, JudgePrompt.prompt(profile: profile, candidate: (c.title, c.channel, c.seconds)))
        }
        let probes = ["Alpha", "Zulu"].map { JudgePrompt.prompt(profile: profile, candidate: ($0, "X", nil)) }
        return try await container.perform { context in
            let model = context.model, tokenizer = context.tokenizer
            guard let a = tokenizer.convertTokenToId("A"), let b = tokenizer.convertTokenToId("B") else {
                throw MLXLMCommon.TokenizerError.missingChatTemplate
            }
            let (p, q) = (tokenizer.encode(text: probes[0], addSpecialTokens: false),
                          tokenizer.encode(text: probes[1], addSpecialTokens: false))
            let prefix = Array(p.prefix(zip(p, q).prefix { $0 == $1 }.count))
            let cache = try model.newCache(parameters: nil)
            if !prefix.isEmpty { eval(model(Self.batch(prefix), cache: cache)); eval(cache) }
            var out: [String: Double] = [:]
            for (id, prompt) in prompts {
                try Task.checkCancellation()
                let full = tokenizer.encode(text: prompt, addSpecialTokens: false)
                let shared = !prefix.isEmpty && full.count > prefix.count && Array(full.prefix(prefix.count)) == prefix
                let logits = shared
                    ? model(Self.batch(Array(full.dropFirst(prefix.count))), cache: cache.map { $0.copy() })
                    : model(Self.batch(full), cache: try model.newCache(parameters: nil))
                let last = logits[0, logits.dim(1) - 1].asType(.float32)
                eval(last)
                out[id] = Double(last[a].item(Float.self) - last[b].item(Float.self))
            }
            return out
        }
    }

    private static func batch(_ tokens: [Int]) -> MLXArray {
        MLXArray(tokens.map(Int32.init), [1, tokens.count])
    }
    #endif
}

nonisolated enum LocalAIMemory {
    /// MLX keeps freed buffers for reuse, by default without a useful limit: gigabytes after a run.
    static func limitCache() {
        #if !targetEnvironment(simulator)
        Memory.cacheLimit = 128 << 20
        #endif
    }
}

nonisolated enum LocalAIRuntimeError: LocalizedError {
    case simulatorUnsupported

    var errorDescription: String? {
        switch self {
        case .simulatorUnsupported:
            "MLX doesn't run in the iOS Simulator; use a physical device."
        }
    }
}

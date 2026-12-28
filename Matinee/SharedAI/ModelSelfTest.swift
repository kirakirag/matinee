#if os(macOS) || DEBUG
import Foundation
import MatineeKit
import MLX
import MLXLMCommon

/// `-modelselftest YES`: downloads the local models if needed, then checks them against the Python reference in
/// ModelSelfTest.json (Scripts/recommendations/selftest_reference.py): e5's vectors by cosine (the Mac's e5-large) and
/// length, JevK5's verdicts on 40 candidates by largest difference and order, the times, the memory, and the
/// tokenizer's tokens. Prints `MODELSELFTEST {...}`, quits.
enum ModelSelfTest {
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "modelselftest") }

    private struct Reference: Decodable {
        struct Text: Decodable { let text: String; let vector: [Float] }
        struct Recent: Decodable { let title: String; let channel: String; let watched: Double? }
        struct Candidate: Decodable { let id: String; let title: String; let channel: String; let seconds: Int?; let logit: Double }
        let e5: [Text], subscriptions: [String], recent: [Recent], dismissed: [String], profile: String
        let candidates: [Candidate]
        let firstPromptTokens: [Int]
    }

    private static func say(_ text: String) { print("MODELSELFTEST \(text)"); fflush(stdout) }

    private static func waitForDownload(_ models: LocalModels) async throws {
        guard models.state != .ready else { return }
        models.download()
        var last = -1
        while models.state != .ready {
            switch models.state {
            case .downloading(let f):
                if Int(f * 100) != last { last = Int(f * 100); say("downloading \(last)%") }
            case .failed(let e): throw NSError(domain: "download", code: 1, userInfo: [NSLocalizedDescriptionKey: e])
            case .absent: throw CancellationError()
            case .ready: return
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// The judge to check. On the Mac, `-modelselftestJudge 4bit` checks the iPhone's 4-bit conversion instead.
    private static func judgeDirectory(_ models: LocalModels) async throws -> URL {
        guard UserDefaults.standard.string(forKey: "modelselftestJudge") == "4bit" else { return models.directory(LocalModels.judge) }
        let spec = LocalModels.judge4bit, dir = models.directory(spec)
        if FileManager.default.fileExists(atPath: dir.appending(path: ".complete").path) { return dir }
        for file in try await HubFile.list(spec) {
            say("fetching \(file.path)")
            try await file.fetch(into: dir) { _ in }
        }
        if spec.needsWrappedQwen35 { try ModelConfig.declareTextModel(in: dir) }
        try Data().write(to: dir.appending(path: ".complete"))
        return dir
    }

    static func run(_ models: LocalModels) async {
        var line: [String: Any] = [:]
        #if targetEnvironment(simulator)
        line["error"] = "MLX doesn't run in the iOS Simulator."
        #else
        do { try await check(models, into: &line) } catch { line["error"] = "\(error)" }
        #endif
        let json = (try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
        say(json ?? "{}")
        exit(0)
    }

    private static func check(_ models: LocalModels, into line: inout [String: Any]) async throws {
        func memory(_ step: String) {
            line["\(step)_peak_mb"] = Memory.peakMemory >> 20
            line["\(step)_held_mb"] = (Memory.activeMemory + Memory.cacheMemory) >> 20
            #if os(iOS)
            line["\(step)_available_mb"] = os_proc_available_memory() >> 20
            #endif
        }
        try await waitForDownload(models)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let ref = try decoder.decode(Reference.self, from: Data(contentsOf: Bundle.main.url(forResource: "ModelSelfTest",
                                                                                           withExtension: "json")!))
        let profile = JudgePrompt.profile(subscriptions: ref.subscriptions,
                                          recent: ref.recent.map { ($0.title, $0.channel, $0.watched) }, dismissed: ref.dismissed)
        line["profile_matches"] = profile == ref.profile

        let embedder = E5Embedder(directory: models.directory(LocalModels.e5), batchSize: LocalModels.batchSize)
        var start = ContinuousClock.now
        func seconds() -> Double { (ContinuousClock.now - start) / .seconds(1) }
        let vectors = try await embedder.vectors(ref.e5.enumerated().map { ("\($0.offset)", $0.element.text) })
        line["e5_seconds"] = seconds()
        line["e5_dimension"] = vectors["0"]?.count ?? 0
        line["e5_norms"] = ref.e5.indices.map { i in sqrt((vectors["\(i)"] ?? []).reduce(0) { $0 + Double($1) * Double($1) }) }
        #if os(macOS)
        line["e5_cos"] = ref.e5.enumerated().map { i, t in
            zip(vectors["\(i)"] ?? [], t.vector).reduce(0) { $0 + Double($1.0) * Double($1.1) }
        }
        #endif
        await embedder.unload()
        memory("e5")

        let directory = try await judgeDirectory(models)
        line["judge_model"] = directory.lastPathComponent
        let tokenizer = try await TransformersTokenizerLoader().load(from: directory)
        let first = ref.candidates[0]
        line["tokens_match"] = tokenizer.encode(text: JudgePrompt.prompt(profile: profile, candidate: (first.title, first.channel, first.seconds)),
                                                addSpecialTokens: false) == ref.firstPromptTokens

        let judge = JevJudge(directory: directory), candidates = ref.candidates.map { ($0.id, $0.title, $0.channel, $0.seconds) }
        Memory.peakMemory = 0
        start = .now
        let logits = try await judge.logits(profile: profile, candidates: candidates)
        line["judge_seconds"] = seconds()
        guard logits.count == candidates.count else {
            throw NSError(domain: "judge", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(logits.count) of \(candidates.count) verdicts"])
        }
        line["judge_maxdiff"] = ref.candidates.map { abs(logits[$0.id]! - $0.logit) }.max() ?? .infinity
        let swiftOrder = ref.candidates.sorted { logits[$0.id]! > logits[$1.id]! }.map(\.id)
        let pythonOrder = ref.candidates.sorted { $0.logit > $1.logit }.map(\.id)
        line["judge_top10_shared"] = Set(swiftOrder.prefix(10)).intersection(pythonOrder.prefix(10)).count
        line["judge_top20_shared"] = Set(swiftOrder.prefix(20)).intersection(pythonOrder.prefix(20)).count
        let pythonRank = Dictionary(uniqueKeysWithValues: pythonOrder.enumerated().map { ($1, Double($0)) })
        let n = Double(swiftOrder.count)
        let d2 = swiftOrder.enumerated().reduce(0.0) { $0 + pow(Double($1.offset) - pythonRank[$1.element]!, 2) }
        line["judge_spearman"] = 1 - 6 * d2 / (n * (n * n - 1))
        // Python's 10th-best verdict: a difference within 0.25 of it is bf16 rounding, not disagreement.
        line["judge_10th_logit_py"] = ref.candidates.map(\.logit).sorted(by: >)[9]
        line["judge_top10_differs"] = Set(swiftOrder.prefix(10)).symmetricDifference(pythonOrder.prefix(10)).sorted().map { id in
            "\(id) swift \(logits[id]!) python \(ref.candidates.first { $0.id == id }!.logit)"
        }
        start = .now
        _ = try await judge.logits(profile: profile, candidates: candidates)
        line["judge_seconds_warm"] = seconds()
        memory("judge")
    }
}
#endif

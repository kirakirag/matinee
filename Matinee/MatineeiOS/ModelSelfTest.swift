#if DEBUG
import Darwin
import Foundation
import MatineeKit
import MLX
import MLXLMCommon
import os

/// `-modelselftest YES`: downloads `e5-small` and `JevK5-chat-mlx-4bit` if missing, runs `e5-small` and the 4-bit judge
/// against the 40 reference candidates in `ModelSelfTest.json`, prints one `MODELSELFTEST {...}` JSON line with Spearman,
/// top-10/top-20 overlap, cold/warm timings, and memory metrics, then exits.
enum ModelSelfTest {
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "modelselftest") }

    private struct Reference: Decodable {
        struct Text: Decodable { let text: String; let vector: [Float] }
        struct Recent: Decodable { let title: String; let channel: String; let watched: Double? }
        struct Candidate: Decodable { let id: String; let title: String; let channel: String; let seconds: Int?; let logit: Double }
        let e5: [Text]
        let subscriptions: [String]
        let recent: [Recent]
        let dismissed: [String]
        let profile: String
        let candidates: [Candidate]
        let firstPromptTokens: [Int]
    }

    private struct MemorySample {
        let availableMB: Int
        let footprintMB: Double
        let peakFootprintMB: Double
    }

    static func runIfRequested() async {
        guard isRequested else { return }
        await run(LocalModels())
    }

    static func run(_ models: LocalModels) async {
        var line: [String: Any] = [:]
        let startMem = sampleMemory()
        var peakFootprintMB = max(startMem.footprintMB, startMem.peakFootprintMB)
        func record(_ key: String, _ mem: MemorySample) {
            peakFootprintMB = max(peakFootprintMB, max(mem.footprintMB, mem.peakFootprintMB))
            line[key] = mem.availableMB
        }

        line["simulator"] = LocalModels.isSimulator
        line["avail_mb_start"] = startMem.availableMB
        line["phys_footprint_mb_start"] = rounded(startMem.footprintMB)

        #if targetEnvironment(simulator)
        line["error"] = "MLX doesn't run in the iOS Simulator; use a physical device."
        #else
        do {
            if models.state != .ready {
                models.download()
                var last = -1
                while true {
                    switch models.state {
                    case .ready:
                        break
                    case .downloading(let fraction):
                        let pct = Int((fraction * 100).rounded())
                        if pct != last {
                            last = pct
                            print("downloading \(pct)%")
                            fflush(stdout)
                        }
                        try await Task.sleep(for: .seconds(1))
                        continue
                    case .failed(let message):
                        throw NSError(domain: "download", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
                    case .absent:
                        throw CancellationError()
                    }
                    break
                }
            }

            guard let url = Bundle.main.url(forResource: "ModelSelfTest", withExtension: "json") else {
                throw NSError(domain: "ModelSelfTest", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "ModelSelfTest.json missing from app bundle."])
            }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let ref = try decoder.decode(Reference.self, from: Data(contentsOf: url))

            let profile = JudgePrompt.profile(
                subscriptions: ref.subscriptions,
                recent: ref.recent.map { ($0.title, $0.channel, $0.watched) },
                dismissed: ref.dismissed
            )
            line["profile_matches"] = profile == ref.profile

            LocalModels.configureMemoryLimit()
            Memory.peakMemory = 0

            // 1. e5-small timing + sanity check (ModelSelfTest.json's reference e5 vectors are 1024-dim from e5-large).
            let embedder = E5Embedder(directory: models.directory(LocalModels.e5), batchSize: 16)
            var start = ContinuousClock.now
            let vectors = try await embedder.vectors(ref.e5.enumerated().map { ("\($0.offset)", $0.element.text) })
            line["e5_seconds"] = rounded((ContinuousClock.now - start) / .seconds(1), places: 3)
            let e5Vectors = ref.e5.indices.compactMap { vectors["\($0)"] }
            line["e5_dimension"] = e5Vectors.first?.count ?? 0
            line["e5_norms_ok"] = e5Vectors.count == ref.e5.count && e5Vectors.allSatisfy { v in
                let norm = sqrt(v.reduce(0.0) { $0 + Double($1) * Double($1) })
                return norm.isFinite && abs(norm - 1.0) < 0.01
            }
            line["mlx_peak_mb_e5"] = rounded(Double(Memory.peakMemory) / Double(1 << 20))
            await embedder.unload()
            LocalModels.clearGPUCache()
            record("avail_mb_after_e5", sampleMemory())

            // 2. 4-bit JevK5 tokenizer check + cold and warm runs over the 40 reference candidates.
            let judgeDir = models.directory(LocalModels.judge)
            line["judge_model"] = LocalModels.judge.repo
            let tokenizer = try await TransformersTokenizerLoader().load(from: judgeDir)
            let first = ref.candidates[0]
            let firstPrompt = JudgePrompt.prompt(profile: profile, candidate: (first.title, first.channel, first.seconds))
            line["tokens_match"] = tokenizer.encode(text: firstPrompt, addSpecialTokens: false) == ref.firstPromptTokens

            let candidates = ref.candidates.map { ($0.id, $0.title, $0.channel, $0.seconds) }
            let judge = JevJudge(directory: judgeDir)

            Memory.peakMemory = 0
            start = ContinuousClock.now
            let logits = try await judge.logits(profile: profile, candidates: candidates)
            line["judge_seconds"] = rounded((ContinuousClock.now - start) / .seconds(1), places: 3)
            line["mlx_peak_mb_judge"] = rounded(Double(Memory.peakMemory) / Double(1 << 20))
            record("avail_mb_after_judge", sampleMemory())

            if logits.count == ref.candidates.count {
                let diffs = ref.candidates.compactMap { c in logits[c.id].map { abs($0 - c.logit) } }
                if let maxDiff = diffs.max(), maxDiff.isFinite {
                    line["judge_maxdiff"] = rounded(maxDiff, places: 4)
                }
                let swiftOrder = ref.candidates.sorted { (logits[$0.id] ?? -.infinity) > (logits[$1.id] ?? -.infinity) }.map(\.id)
                let pythonOrder = ref.candidates.sorted { $0.logit > $1.logit }.map(\.id)
                line["judge_top10_shared"] = Set(swiftOrder.prefix(10)).intersection(pythonOrder.prefix(10)).count
                line["judge_top20_shared"] = Set(swiftOrder.prefix(20)).intersection(pythonOrder.prefix(20)).count
                let pythonRank = Dictionary(uniqueKeysWithValues: pythonOrder.enumerated().map { ($1, Double($0)) })
                let n = Double(swiftOrder.count)
                let d2 = swiftOrder.enumerated().reduce(0.0) { $0 + pow(Double($1.offset) - (pythonRank[$1.element] ?? 0), 2) }
                let rho = 1 - 6 * d2 / (n * (n * n - 1))
                if rho.isFinite { line["judge_spearman"] = rounded(rho, places: 4) }
                line["judge_10th_logit_py"] = rounded(ref.candidates.map(\.logit).sorted(by: >)[9], places: 4)
                line["judge_top10_differs"] = Set(swiftOrder.prefix(10)).symmetricDifference(pythonOrder.prefix(10)).sorted().compactMap { id -> String? in
                    guard let s = logits[id], let p = ref.candidates.first(where: { $0.id == id })?.logit else { return nil }
                    return "\(id) swift \(String(format: "%.3f", s)) python \(String(format: "%.3f", p))"
                }
            } else {
                line["error"] = "Judge returned \(logits.count) of \(ref.candidates.count) logits."
            }

            start = ContinuousClock.now
            _ = try await judge.logits(profile: profile, candidates: candidates)
            line["judge_seconds_warm"] = rounded((ContinuousClock.now - start) / .seconds(1), places: 3)
            line["mlx_peak_mb_total"] = rounded(Double(Memory.peakMemory) / Double(1 << 20))
            LocalModels.clearGPUCache()
        } catch {
            line["error"] = "\(error)"
        }
        #endif

        let endMem = sampleMemory()
        record("avail_mb_end", endMem)
        line["phys_footprint_mb_end"] = rounded(endMem.footprintMB)
        line["phys_footprint_mb_peak"] = rounded(peakFootprintMB)

        let json = (try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) }
        print("MODELSELFTEST \(json ?? "{}")")
        fflush(stdout)
        exit(0)
    }

    private static func sampleMemory() -> MemorySample {
        let availMB = os_proc_available_memory() / (1 << 20)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else {
            return MemorySample(availableMB: availMB, footprintMB: 0, peakFootprintMB: 0)
        }
        let scale = Double(1 << 20)
        let current = Double(info.phys_footprint) / scale
        let peak = Double(max(Int64(info.phys_footprint), info.ledger_phys_footprint_peak)) / scale
        return MemorySample(availableMB: availMB, footprintMB: current, peakFootprintMB: peak)
    }

    private static func rounded(_ value: Double, places: Int = 1) -> Double {
        let p = pow(10.0, Double(places))
        return (value * p).rounded() / p
    }
}
#endif

import Foundation
import MatineeKit
import Testing

@Test func modelSpecFolderUsesShortRevision() {
    let spec = ModelSpec(repo: "mlx-community/JevK5-chat-mlx-4bit",
                         revision: "a5a8e9e3d0eadea0ab4a8def2ec337d681b4ab82",
                         files: ["config.json"])
    #expect(spec.folder == "mlx-community--JevK5-chat-mlx-4bit@a5a8e9e3d0ea")
}

@Test func hubFileParsesTreeWithLFSAndPlainEntries() throws {
    let spec = ModelSpec(repo: "org/model", revision: "1234567890ab", files: ["config.json", "model.safetensors"])
    let json = Data("""
    [
      {"path": "config.json", "size": 655},
      {"path": "model.safetensors", "size": 134, "lfs": {"oid": "abc123", "size": 470641600}},
      {"path": "README.md", "size": 100}
    ]
    """.utf8)
    let files = try HubFile.parseTree(json, spec: spec)
    #expect(files.count == 2)
    #expect(files[0].path == "config.json")
    #expect(files[0].size == 655)
    #expect(files[0].sha256 == nil)
    #expect(files[1].path == "model.safetensors")
    #expect(files[1].size == 470641600)
    #expect(files[1].sha256 == "abc123")
}

@Test func modelConfigReadsPadTokenIdAndDeclaresQwen35() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "matinee-model-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let config = Data(#"{"model_type":"qwen3_5_text","pad_token_id":0}"#.utf8)
    try config.write(to: dir.appending(path: "config.json"))
    #expect(ModelConfig.padTokenId(in: dir, fallback: 1) == 0)

    try ModelConfig.declareTextModel(in: dir)
    let updated = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appending(path: "config.json"))) as? [String: Any]
    #expect(updated?["model_type"] as? String == "qwen3_5")
}

@Test func localInferencePolicyChecksAllGuards() {
    #expect(LocalInferencePolicy.evaluate(
        isEnabled: true, modelsReady: true, isPlayingVideo: false, isSimulator: false,
        thermalState: .fair, isLowPowerMode: false, availableMemoryBytes: 4 << 30, requiredMemoryBytes: 3 << 30
    ) == .run)

    #expect(LocalInferencePolicy.evaluate(
        isEnabled: true, modelsReady: true, isPlayingVideo: true, isSimulator: false,
        thermalState: .nominal, isLowPowerMode: false, availableMemoryBytes: 4 << 30, requiredMemoryBytes: 3 << 30
    ) == .skip(.videoPlaying))

    #expect(LocalInferencePolicy.evaluate(
        isEnabled: true, modelsReady: true, isPlayingVideo: false, isSimulator: true,
        thermalState: .nominal, isLowPowerMode: false, availableMemoryBytes: nil, requiredMemoryBytes: 0
    ) == .skip(.simulatorUnsupported))

    #expect(LocalInferencePolicy.evaluate(
        isEnabled: true, modelsReady: true, isPlayingVideo: false, isSimulator: false,
        thermalState: .serious, isLowPowerMode: false, availableMemoryBytes: 4 << 30, requiredMemoryBytes: 3 << 30
    ) == .skip(.thermalState(.serious)))

    #expect(LocalInferencePolicy.evaluate(
        isEnabled: true, modelsReady: true, isPlayingVideo: false, isSimulator: false,
        thermalState: .nominal, isLowPowerMode: true, availableMemoryBytes: 4 << 30, requiredMemoryBytes: 3 << 30
    ) == .skip(.lowPowerMode))

    #expect(LocalInferencePolicy.evaluate(
        isEnabled: true, modelsReady: true, isPlayingVideo: false, isSimulator: false,
        thermalState: .nominal, isLowPowerMode: false, availableMemoryBytes: 2 << 30, requiredMemoryBytes: 3 << 30
    ) == .skip(.lowMemory(availableBytes: 2 << 30, requiredBytes: 3 << 30)))
}

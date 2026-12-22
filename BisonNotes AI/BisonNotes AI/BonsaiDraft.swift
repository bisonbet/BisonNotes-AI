#if os(macOS) && canImport(MLXLLM)
import CryptoKit
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN

enum BonsaiDraft {
    static let filename = "mtp/mtp-v2-head.safetensors"
    static let byteCount = 265_528_088
    static var requested: Bool {
        MLXSwiftSettingsKeys.supportsDraft(for: MLXSwiftSettingsKeys.macModelId, ramGB: DeviceCapabilities.totalRAMInGB)
            && UserDefaults.standard.bool(forKey: MLXSwiftSettingsKeys.draftEnabled)
    }

    static var isInstalled: Bool {
        let file = LocalMLXModels.directory(MLXSwiftSettingsKeys.macModelId).appendingPathComponent(filename)
        return (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == byteCount
    }

    // Prism's v2 sidecar uses GGUF stems. MLX Swift expects Qwen's single predictor layer,
    // sharing the verifier's embedding and output head. See runtime/mtp_artifact.py in the pack.
    private static let names = [
        "nextn.eh_proj": "fc", "nextn.enorm": "pre_fc_norm_embedding",
        "nextn.hnorm": "pre_fc_norm_hidden", "nextn.shared_head_norm": "norm",
        "attn_norm": "layers.0.input_layernorm", "post_attention_norm": "layers.0.post_attention_layernorm",
        "attn_q": "layers.0.self_attn.q_proj", "attn_k": "layers.0.self_attn.k_proj",
        "attn_v": "layers.0.self_attn.v_proj", "attn_output": "layers.0.self_attn.o_proj",
        "attn_q_norm": "layers.0.self_attn.q_norm", "attn_k_norm": "layers.0.self_attn.k_norm",
        "ffn_gate": "layers.0.mlp.gate_proj", "ffn_up": "layers.0.mlp.up_proj", "ffn_down": "layers.0.mlp.down_proj"
    ]

    static func load(from folder: URL) throws -> MTPDrafterContainer {
        let url = folder.appendingPathComponent(filename)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == "56bbaf0da659f7db9b5b8878d02088775ec8324fcf92dba450cd929fb3431885" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let config = try JSONDecoder().decode(
            Qwen35Configuration.self, from: Data(contentsOf: folder.appendingPathComponent("config.json"))
        )
        let model = Qwen35MTPDraftModel(config, preconvertedNorms: true)
        let tensors = try loadArrays(url: url)
        var weights = [String: MLXArray]()
        for (name, tensor) in tensors {
            guard let dot = name.lastIndex(of: "."), let path = names[String(name[..<dot])] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            weights["mtp." + path + name[dot...]] = tensor.ndim == 1 ? tensor.asType(.float16) : tensor
        }
        quantize(model: model, groupSize: 32, bits: 4, mode: .affine) { path, _ in
            weights[path + ".scales"] != nil
        }
        try model.update(parameters: ModuleParameters.unflattened(weights), verify: [.all])
        model.train(false)
        eval(model)
        return MTPDrafterContainer(context: .init(configuration: .init(directory: folder), model: model))
    }
}
#endif

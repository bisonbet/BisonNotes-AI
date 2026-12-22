#if canImport(MLXLLM) && canImport(MLXLMCommon)
import Foundation
import Hub
import MLXLLM
import MLXLMCommon
import Tokenizers

enum LocalMLXModels {
    // Preserve the download base used by MLXLMCommon 2.x across upgrades.
    private static let hub = HubApi(
        downloadBase: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    )

    // Only the main pack is needed. Recursive globs would include the optional mtp/ draft weights.
    static let bonsaiFiles = [
        "config.json", "generation_config.json", "model.safetensors", "hadamard.json",
        "tokenizer.json", "tokenizer_config.json", "chat_template.jinja"
    ]

    static func directory(_ id: String) -> URL {
        hub.localRepoLocation(Hub.Repo(id: id))
    }

    static func isComplete(_ id: String) -> Bool {
        isComplete(id, at: directory(id))
    }

    static func isComplete(_ id: String, at folder: URL) -> Bool {
        guard MLXSwiftSettingsKeys.bonsai2IDs.contains(id) || MLXSwiftSettingsKeys.legacyIDs.contains(id),
              CacheMaintenancePolicy.isMaterializedModelComplete(at: folder) else { return false }
        let files = MLXSwiftSettingsKeys.bonsai2IDs.contains(id)
            ? bonsaiFiles : ["model.safetensors", "tokenizer.json", "tokenizer_config.json", "chat_template.jinja"]
        return files.allSatisfy { CacheMaintenancePolicy.isNonEmptyRegularFile(folder.appendingPathComponent($0)) }
    }

    static func download(
        id: String, revision: String = "main", matching files: [String],
        progress: @escaping @Sendable (Progress) -> Void
    ) async throws {
        _ = try await hub.snapshot(
            from: Hub.Repo(id: id), revision: revision, matching: files, progressHandler: progress
        )
    }

    static func load(from folder: URL) async throws -> ModelContainer {
        try await LLMModelFactory.shared.loadContainer(from: folder, using: LocalTokenizerLoader())
    }
}

// MLX LM 3 separates the tokenizer implementation from its inference API.
private struct LocalTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let tokenizer = try await AutoTokenizer.from(modelFolder: directory)
        guard tokenizer.hasChatTemplate else { throw MLXLMCommon.TokenizerError.missingChatTemplate }
        return LocalTokenizer(base: tokenizer)
    }
}

private struct LocalTokenizer: MLXLMCommon.Tokenizer {
    let base: any Tokenizers.Tokenizer
    var bosToken: String? { base.bosToken }
    var eosToken: String? { base.eosToken }
    var unknownToken: String? { base.unknownToken }

    func convertTokenToId(_ token: String) -> Int? { base.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { base.convertIdToToken(id) }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        base.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        base.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        try base.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
    }
}
#endif

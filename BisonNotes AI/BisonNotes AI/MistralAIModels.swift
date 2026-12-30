//
//  MistralAIModels.swift
//  Audio Journal
//
//  Mistral AI models and configuration for AI summarization
//

import Foundation

// MARK: - Mistral AI Models

/// Models offered by the native Mistral summarization engine.
enum MistralAIModel: String, CaseIterable {
    case mistralLarge4 = "mistral-large-4-0"
    case mistral5Flash = "mistral-5-flash"
    case mistralMedium35 = "mistral-medium-3-5"

    static let defaultModel = MistralAIModel.mistralLarge4
    static let storageKey = "mistralModel"

    private static let replacements: [String: Self] = [
        "mistral-large-2512": .mistralLarge4,
        "mistral-small-2603": .mistral5Flash,
        "mistral-medium-2508": .mistralMedium35,
        "magistral-medium-2509": .mistralMedium35
    ]

    static func resolved(_ saved: String?) -> Self {
        guard let saved else { return defaultModel }
        return replacements[saved] ?? Self(rawValue: saved) ?? defaultModel
    }

    static func current(in defaults: UserDefaults = .standard) -> Self {
        resolved(defaults.string(forKey: storageKey))
    }

    static func migrateSavedSelection(in defaults: UserDefaults = .standard) {
        guard let saved = defaults.string(forKey: storageKey),
              let replacement = replacements[saved] else { return }
        defaults.set(replacement.rawValue, forKey: storageKey)
    }

    var displayName: String {
        switch self {
        case .mistralLarge4: return "Mistral Large 4"
        case .mistral5Flash: return "Mistral 5 Flash"
        case .mistralMedium35: return "Mistral Medium 3.5"
        }
    }

    var description: String {
        switch self {
        case .mistralLarge4: return "For complex recordings and detailed summaries."
        case .mistral5Flash: return "Preview model for quick summaries of long recordings."
        case .mistralMedium35: return "Available until April 30, 2027. Mistral recommends Large 4 for new setups."
        }
    }

    var maxTokens: Int { 8_192 }

    /// App chunk size, leaving room for prompts, reasoning and output on every model.
    var contextWindow: Int { 128_000 }

    var costTier: String { self == .mistralLarge4 ? "Premium" : "Standard" }

    /// Rate limit delay in nanoseconds between chunk processing requests.
    var rateLimitDelay: UInt64 { self == .mistralLarge4 ? 500_000_000 : 300_000_000 }
}

// MARK: - Mistral AI Configuration

/// Configuration for Mistral AI summarization service
///
/// Note: Uses default Equatable implementation. TimeInterval (Double) uses exact equality,
/// which is appropriate here since timeout values are constants, not computed values.
struct MistralAIConfig: Equatable {
    let apiKey: String
    let model: MistralAIModel
    let baseURL: String
    let temperature: Double
    let maxTokens: Int
    let timeout: TimeInterval
    let supportsJsonResponseFormat: Bool

    static var `default`: MistralAIConfig {
        return MistralAIConfig(
            apiKey: "",
            model: .defaultModel,
            baseURL: "https://api.mistral.ai/v1",
            temperature: 0.1,
            maxTokens: 4096,
            timeout: SummarizationTimeouts.current(),
            supportsJsonResponseFormat: true
        )
    }

    /// Check if the base URL is the official Mistral API
    var isOfficialMistralAPI: Bool {
        return baseURL.contains("api.mistral.ai")
    }
}

// MARK: - Mistral Chat Completion Request

/// Mistral-specific chat completion request that uses `max_tokens` instead of `max_completion_tokens`.
struct MistralChatCompletionRequest: Codable {
    let model: String
    let messages: [ChatMessage]
    let temperature: Double?
    let maxTokens: Int?
    let responseFormat: ResponseFormat?
    let reasoningEffort: String?

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case temperature
        case maxTokens = "max_tokens"
        case responseFormat = "response_format"
        case reasoningEffort = "reasoning_effort"
    }

    init(
        model: String,
        messages: [ChatMessage],
        temperature: Double?,
        maxTokens: Int?,
        responseFormat: ResponseFormat?,
        reasoningEffort: String? = nil
    ) {
        self.model = model
        self.messages = messages
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.responseFormat = responseFormat
        self.reasoningEffort = reasoningEffort
    }

}

import Foundation

/// Keep pre-upgrade preferences separate from Prism's two Bonsai 2 sampling profiles.
struct MLXSampling {
    let enableThinking: Bool?
    let temperature: Double
    let topK: Int
    let topP: Double
    let repetitionPenalty: Double
    let presencePenalty: Float?
    let penaltyWindow: Int
    let prefix: String

    static let standardPrefix = "bonsai2.standard."
    static let thinkingPrefix = "bonsai2.thinking."
    static let macPrefix = "bonsai25."
    static let backupKeys = [standardPrefix, thinkingPrefix, macPrefix].flatMap { prefix in
        [MLXSwiftSettingsKeys.temperature, MLXSwiftSettingsKeys.topK, MLXSwiftSettingsKeys.topP,
         MLXSwiftSettingsKeys.repetitionPenalty].map { prefix + $0 }
    }

    init(modelID: String, thinking: Bool, defaults: UserDefaults? = .standard) {
        let current = MLXSwiftSettingsKeys.bonsai2IDs.contains(modelID)
        // The 2.5 pack publishes its own generation_config.json and uses greedy decoding for MTP.
        let mac = modelID == MLXSwiftSettingsKeys.macModelId
        let modePrefix = thinking ? Self.thinkingPrefix : Self.standardPrefix
        let prefix = mac ? Self.macPrefix : (current ? modePrefix : "")
        self.prefix = prefix
        func value<T>(_ key: String, _ fallback: T) -> T {
            defaults?.object(forKey: prefix + key) as? T ?? fallback
        }
        enableThinking = current ? thinking : (thinking ? true : nil)
        temperature = value(MLXSwiftSettingsKeys.temperature, current && (mac || thinking) ? 1.0 : 0.7)
        topK = value(MLXSwiftSettingsKeys.topK, current ? 20 : 40)
        topP = value(MLXSwiftSettingsKeys.topP, current && !mac && !thinking ? 0.80 : 0.95)
        repetitionPenalty = value(MLXSwiftSettingsKeys.repetitionPenalty, current ? 1.0 : 1.1)
        presencePenalty = current && !mac ? (thinking ? 1.0 : 1.5) : nil
        penaltyWindow = current ? 64 : 20
    }
}

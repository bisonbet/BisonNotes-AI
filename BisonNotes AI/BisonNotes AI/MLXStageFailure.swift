import Foundation

/// Only content failures can be retried on smaller excerpts. Lifecycle and resource
/// interruptions keep their own recovery policies.
struct MLXStageFailure: LocalizedError, Sendable {
    enum Reason: String, Error {
        case length = "reached the output limit"
        case repetition = "began repeating the same text"
        case empty = "returned no usable text"
        case context = "exceeded the available context"
        case incomplete = "ended before completion"
        case stalled = "stopped producing tokens"
        case timeout = "reached its time limit"
    }

    let stage: String
    let reason: Reason
    let mode: MLXProcessingMode

    // The queue persists only a localized error string. Keep this discriminator stable.
    static let prefix = "Local summary stopped during "
    static let fallback = "Continue in Sectioned mode to skip mapping and cross-section review."

    static func validatedResponse(
        _ response: String, repeating: Bool, truncated: Bool, completed: Bool
    ) throws -> String {
        if repeating { throw Reason.repetition }
        if truncated { throw Reason.length }
        guard completed else { throw Reason.incomplete }
        let cleaned = MLXSwiftResponseCleaner.stripThinking(from: response)
        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Reason.empty }
        return cleaned
    }

    var errorDescription: String? {
        let message = "\(Self.prefix)\(stage). The model \(reason.rawValue)."
        if mode == .comprehensive { return message + " " + Self.fallback }
        return message + " Try shorter excerpts or a different model."
    }
}

/// A bounded suffix catches short loops as well as repeating sentences.
/// Require at least 48 identical periodic tokens and at least four full cycles.
struct MLXRepetitionGuard {
    private var recent: [Int] = []

    mutating func repeats(_ token: Int) -> Bool {
        recent.append(token)
        if recent.count > 512 { recent.removeFirst(128) }
        guard recent.count >= 48, recent.count.isMultiple(of: 8) else { return false }
        let end = recent.count
        for period in 1...min(96, end / 4) where recent[end - 1 - period] == token {
            let span = max(48, period * 4)
            if recent[(end - span + period)...].elementsEqual(recent[(end - span)..<(end - period)]) {
                return true
            }
        }
        return false
    }
}

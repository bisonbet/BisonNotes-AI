import Foundation

// MARK: - Summarization Errors

enum SummarizationError: Error, LocalizedError {
    case transcriptTooShort
    case transcriptTooLong(maxLength: Int)
    case aiServiceUnavailable(service: String)
    case processingTimeout
    case insufficientContent
    case networkError(underlying: Error)
    case quotaExceeded
    case invalidInput
    case processingFailed(reason: String)
    case configurationRequired(message: String)
    case contentSafetyBlock(engine: String)
    case responseTruncated(service: String, tokenLimit: Int, reasoningTokens: Int?)
    case unusableModelResponse(service: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .transcriptTooShort:
            return "Transcript is too short to summarize effectively (minimum 50 words required)"
        case .transcriptTooLong(let maxLength):
            return "Transcript exceeds maximum length of \(maxLength) words for processing"
        case .aiServiceUnavailable(let service):
            return "\(service) is currently unavailable. Please try again later."
        case .processingTimeout:
            return "Summarization took too long and was cancelled. Try with a shorter recording."
        case .insufficientContent:
            return "Not enough meaningful content found for summarization"
        case .networkError(let underlying):
            return "Network error occurred: \(underlying.localizedDescription)"
        case .quotaExceeded:
            return "AI service quota exceeded. Please try again later."
        case .invalidInput:
            return "Invalid input provided for summarization"
        case .processingFailed(let reason):
            return reason
        case .configurationRequired(let message):
            return message
        case .contentSafetyBlock(let engine):
            return "\(engine) blocked this content due to safety guardrails. Please try a different AI engine."
        case .unusableModelResponse(let service, let reason):
            return "\(service) returned an unusable response (\(reason)). Lower reasoning effort, choose another model, or shorten the transcript."
        case .responseTruncated(let service, let tokenLimit, let reasoningTokens):
            if let reasoningTokens, reasoningTokens > 0 {
                return "\(service) hit its \(tokenLimit)-token output limit before finishing. "
                    + "\(reasoningTokens) of those tokens were the model's own thinking, leaving too few for the summary. "
                    + "Increase Max Tokens in Settings, choose a model with a larger output limit, or shorten the transcript."
            }
            return "\(service) hit its \(tokenLimit)-token output limit before finishing the summary. "
                + "Increase Max Tokens in Settings, choose a model with a larger output limit, or shorten the transcript."
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .transcriptTooShort:
            return "Try recording a longer audio clip with more content."
        case .transcriptTooLong:
            return "Try breaking the recording into smaller segments."
        case .aiServiceUnavailable:
            return "Switch to a different AI method in settings or try again later."
        case .processingTimeout:
            return "Try with a shorter recording, check your connection, or increase the AI timeout in Settings > AI Processing."
        case .insufficientContent:
            return "Ensure your recording contains clear speech with actionable content."
        case .networkError:
            return "Check your internet connection and try again."
        case .quotaExceeded:
            return "Wait a few minutes before trying again, or switch to a different AI method."
        case .invalidInput:
            return "Please ensure the recording was transcribed properly."
        case .processingFailed:
            return "Try regenerating the summary or switch to a different AI method."
        case .configurationRequired:
            return "Go to Settings to configure an AI engine for summarization."
        case .contentSafetyBlock:
            return "This transcript triggered safety filters on this AI engine. Try a different AI engine in Settings (e.g., Mistral, Gemini, or a compatible API)."
        case .responseTruncated:
            return "Increase Max Tokens for this engine in Settings, choose a model with a larger output limit, or shorten the transcript."
        case .unusableModelResponse:
            return "Choose a lower reasoning effort, another model, or shorten the transcript."
        }
    }
}


/// Re-throws cancellation and output-limit errors that fallback paths must not hide.
func rethrowTerminalSummarizationError(_ error: Error) throws {
    if Task.isCancelled || error is CancellationError {
        throw CancellationError()
    }
    if let summarizationError = error as? SummarizationError,
       case .responseTruncated = summarizationError {
        throw summarizationError
    }
}

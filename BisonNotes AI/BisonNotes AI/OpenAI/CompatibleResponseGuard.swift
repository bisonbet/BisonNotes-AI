import Foundation

/// Validates compatible model output before JSON or summary parsing can hide a bad generation.
enum CompatibleResponseGuard {
    static func validatedContent(
        _ content: String,
        model: String,
        finishReason: String? = nil,
        requestedBudget: Int? = nil,
        usage: Usage? = nil
    ) throws -> String {
        let visible = SummaryThinkingResponseCleaner.stripDelimitedThinking(from: content)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !visible.isEmpty else {
            logFailure(model: model, finishReason: finishReason, requestedBudget: requestedBudget, usage: usage)
            throw SummarizationError.unusableModelResponse(
                service: "Compatible API (\(model))",
                reason: "the response contained only hidden reasoning or no answer"
            )
        }
        guard !isLooping(visible) else {
            logFailure(model: model, finishReason: finishReason, requestedBudget: requestedBudget, usage: usage)
            throw SummarizationError.unusableModelResponse(
                service: "Compatible API (\(model))",
                reason: "the response repeated the same text"
            )
        }
        return visible
    }

    static func logFailure(model: String, finishReason: String?, requestedBudget: Int?, usage: Usage?) {
        let safeModel = sanitized(model)
        let safeFinishReason = sanitized(finishReason ?? "unknown")
        AppLog.shared.networking(
            "Compatible response rejected model=\(safeModel) finish_reason=\(safeFinishReason) "
                + "requested_budget=\(requestedBudget.map { String($0) } ?? "unknown") "
                + "prompt_tokens=\(usage.map { String($0.promptTokens) } ?? "unknown") "
                + "completion_tokens=\(usage.map { String($0.completionTokens) } ?? "unknown") "
                + "reasoning_tokens=\(usage?.reasoningTokens.map { String($0) } ?? "unknown")",
            level: .error
        )
    }

    private static func sanitized(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._:-"))
        let scalars = value.unicodeScalars.filter { allowed.contains($0) }.prefix(120)
        return String(String.UnicodeScalarView(scalars))
    }

    static func transcriptChunks(
        _ text: String,
        model: String,
        baseURL: String?,
        discoveredContextLimit: Int? = nil
    ) throws -> [String] {
        let profile = CompatibleCapabilities.resolve(model: model, baseURL: baseURL ?? "")
        let contextLimit = discoveredContextLimit ?? profile.contextLimit
        let inputLimit = contextLimit.map { max(1_000, $0 - 2_048) } ?? 16_000
        let boundedInputLimit = profile.reasoning ? min(16_000, inputLimit) : inputLimit
        let shouldChunk = contextLimit != nil || profile.reasoning || SummaryThinkingModelCatalog.emitsReasoningTokens(
            modelName: model,
            engine: .openAICompatible,
            baseURL: baseURL
        )
        guard shouldChunk, TokenManager.needsChunking(text, maxTokens: boundedInputLimit) else { return [text] }

        var chunks = TokenManager.chunkText(text, maxTokens: boundedInputLimit)
        chunks = chunks.flatMap { splitOversizedChunk($0, limit: boundedInputLimit) }
        guard chunks.count <= 64 else {
            throw SummarizationError.unusableModelResponse(
                service: "Compatible API (\(model))",
                reason: "this transcript exceeds the safe chunk limit; split it into shorter recordings and retry"
            )
        }
        return chunks
    }

    static func splitOversizedChunk(_ chunk: String, limit: Int = 16_000) -> [String] {
        guard TokenManager.getTokenCount(chunk) > limit else { return [chunk] }
        var output: [String] = []
        var current = ""
        var currentTokens = 0
        for word in chunk.split(whereSeparator: \.isWhitespace) {
            let piece = String(word)
            let pieceTokens = TokenManager.getTokenCount(piece)
            if pieceTokens > max(1, limit * 3 / 4) {
                if !current.isEmpty {
                    output.append(current)
                    current = ""
                    currentTokens = 0
                }
                var segment = ""
                for character in piece {
                    segment.append(character)
                    if segment.count >= 4_000 {
                        output.append(segment)
                        segment = ""
                    }
                }
                if !segment.isEmpty {
                    current = segment
                    currentTokens = TokenManager.getTokenCount(segment)
                }
                continue
            }
            let addedTokens = pieceTokens + (current.isEmpty ? 0 : 1)
            if currentTokens + addedTokens > limit, !current.isEmpty {
                output.append(current)
                current = piece
                currentTokens = pieceTokens
            } else {
                current = current.isEmpty ? piece : current + " " + piece
                currentTokens += addedTokens
            }
        }
        if !current.isEmpty { output.append(current) }
        return output
    }

    private static func isLooping(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 60 else { return false }
        for phraseLength in 4...12 where words.count >= phraseLength * 4 {
            var index = 0
            while index + phraseLength * 4 <= words.count {
                let phrase = Array(words[index..<(index + phraseLength)])
                var repetitions = 1
                var cursor = index + phraseLength
                while cursor + phraseLength <= words.count,
                      Array(words[cursor..<(cursor + phraseLength)]) == phrase {
                    repetitions += 1
                    cursor += phraseLength
                    if repetitions >= 4 { return true }
                }
                index += 1
            }
        }
        return false
    }
}

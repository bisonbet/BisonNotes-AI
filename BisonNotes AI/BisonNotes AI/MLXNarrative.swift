import Foundation

/// Long recordings are written as consecutive, finished sections. This keeps the
/// word budget proportional even when a single response could never contain it.
struct MLXNarrative {
    let level: SummaryDetailLevel
    let words: Int

    init(_ text: String, level: SummaryDetailLevel) {
        self.level = level
        words = Self.count(text)
    }

    static func count(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }

    static func bodyWords(_ markdown: String) -> Int {
        markdown.split(whereSeparator: { $0.isNewline }).reduce(0) { total, line in
            line.hasPrefix("#") ? total : total + line.split(whereSeparator: { $0.isWhitespace }).count
        }
    }

    private var percentage: Int {
        switch level {
        case .concise: 5
        case .balanced: 10
        case .detailed: 15
        }
    }

    var minimum: Int { (words * percentage + 99) / 100 }

    /// Reserve room for titles, tasks, reminders and tokenization overhead.
    func partWordLimit(outputTokens: Int) -> Int {
        let capacity = max(300, (outputTokens - 256) * 100 / (2 * (percentage + 5)))
        return min(2_400, capacity)
    }

    func guidance(section: Bool) -> String {
        let format: String
        if section {
            format = """
            Write one finished section of a longer account. Start with a descriptive ### topic heading in the \
            transcript's language. Skip introductions, wrap-ups and references to chunks.
            """
        } else if words >= 1_200 {
            format = "Use 2–4 descriptive ### headings unless the user supplied an outline."
        } else {
            format = "Group related points together."
        }
        return """
        Narrative depth: \(level.displayName). \(lengthGuidance) Count only the Summary body, excluding headings \
        and lists of tasks, reminders and titles. \(format)
        Use the user's focus, language and tone within this structure. Preserve uncertainty. Report only stated \
        facts and quantities. Never infer totals. Keep each decision linked to its own topic, people and dates. \
        Distinguish proposals, deferrals, approvals and rejections. When many items sound similar, omit uncertain \
        associations. If evidence is sparse or repetitive, write less. Never pad, repeat or invent details.
        """
    }

    func revision(for body: String) -> String? {
        let actual = Self.bodyWords(body)
        guard words >= 300, actual * 10 < minimum * 9 else { return nil }
        return """
        The previous draft had only \(actual) narrative words. Aim for \(minimum) or more.
        Revisit the source for missing examples, reasons, decisions and changes. Keep the requested format.
        Where the source has too little information, stay concise. Never add filler or speculate.
        """
    }

    func prefers(_ candidate: String, over original: String) -> Bool {
        let length = Self.bodyWords(candidate)
        return length > Self.bodyWords(original) && length <= minimum * 2
    }

    private var lengthGuidance: String {
        guard words >= 300 else { return "Keep this short excerpt proportionate." }
        let size = "For \(words) source words, aim for \(minimum) narrative words"
        let sentences = max(1, minimum / 20)
        switch level {
        case .concise:
            return "\(size) (5%). Use about \(sentences) short sentences. Give only central points and outcomes."
        case .balanced:
            return "\(size) (10%). Use about \(sentences) sentences. Cover key developments, reasons and outcomes. "
                + "Group similar points together and select only representative examples."
        case .detailed:
            let paragraphs = max(1, (minimum + 74) / 75)
            return "\(size) or more (at least 15%). Develop roughly \(paragraphs) paragraphs of 70–90 words each "
                + "or equivalent grouped bullets. Trace what changed, why and what remains open. Preserve relevant "
                + "names, dates, examples, quantities, alternatives, rationale and conclusions."
        }
    }
}

// MARK: - Assembly

extension MLXNarrative {
    /// Keep generated sections intact instead of asking the model to summarize
    /// them a second time. Each excerpt has already used its own word budget.
    static func assemble(_ sections: [SummarizationResult], source: String) -> SummarizationResult {
        let bodies = sections.enumerated().map { index, result in
            let body = result.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            if body.hasPrefix("### ") { return body }
            let topic = result.titles.first?.text ?? "Part \(index + 1)"
            return "### \(topic)\n\n\(body)"
        }
        // Take one candidate per section before considering second choices.
        let candidates = (0..<5).flatMap { index in
            sections.compactMap { $0.titles.indices.contains(index) ? $0.titles[index] : nil }
        }
        return SummarizationResult(
            summary: bodies.joined(separator: "\n\n"),
            tasks: unique(sections.flatMap(\.tasks), by: \.text),
            reminders: unique(sections.flatMap(\.reminders), by: \.text),
            titles: Array(unique(candidates, by: \.text).prefix(5)),
            contentType: ContentAnalyzer.classifyContent(source)
        )
    }

    private static func unique<Item>(_ items: [Item], by key: KeyPath<Item, String>) -> [Item] {
        var seen = Set<String>()
        return items.filter { item in
            let normalized = item[keyPath: key].lowercased().split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return !normalized.isEmpty && seen.insert(normalized).inserted
        }
    }
}

enum MLXTranscriptSplitter {
    /// Spread words evenly, then use token-aware subdivision only where necessary.
    static func sections(_ text: String, words: Int, limit: Int, count: (String) -> Int) -> [String] {
        let tokens = text.split(whereSeparator: { $0.isWhitespace })
        let total = max(1, (tokens.count + words - 1) / words)
        var start = text.startIndex
        var output: [String] = []
        for part in 1...total {
            var end = text.endIndex
            if part < total {
                let index = tokens.count * part / total
                let range = max(0, index - 40)..<min(tokens.count - 1, index + 40)
                let sentence = range.filter { tokens[$0].last.map { ".!?。！？".contains($0) } == true }
                    .min { abs($0 - index) < abs($1 - index) }
                end = tokens[sentence.map { $0 + 1 } ?? index].startIndex
            }
            output += split(String(text[start..<end]), limit: limit, count: count)
            start = end
        }
        return output
    }

    /// Prefer a nearby sentence ending. Keep every character, including whitespace,
    /// when splitting unpunctuated or multilingual transcripts.
    static func split(
        _ text: String, limit: Int, wordLimit: Int = .max, count: (String) -> Int
    ) -> [String] {
        guard text.count > 1, MLXNarrative.count(text) > wordLimit || count(text) > limit else { return [text] }
        guard let (left, right) = halves(text) else { return [text] }
        return split(left, limit: limit, wordLimit: wordLimit, count: count)
            + split(right, limit: limit, wordLimit: wordLimit, count: count)
    }

    static func halves(_ text: String) -> (String, String)? {
        guard text.count > 1 else { return nil }
        let middle = text.index(text.startIndex, offsetBy: text.count / 2)
        let end = text.index(middle, offsetBy: min(240, text[middle...].count / 4))
        let window = text[middle..<end]
        let boundary = window.indices.first { index in
            text[index].isWhitespace && ".!?。！？".contains(text[text.index(before: index)])
        } ?? window.firstIndex(where: { $0.isWhitespace }) ?? middle
        return (String(text[..<boundary]), String(text[boundary...]))
    }
}

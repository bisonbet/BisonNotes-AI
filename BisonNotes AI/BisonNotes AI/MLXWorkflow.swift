import Foundation

#if canImport(MLXLLM) && canImport(MLXLMCommon)
struct MLXWorkflow: Sendable {
    let model: String
    let mode: MLXProcessingMode
    let monitor: MLXRunMonitor
    let count: @Sendable (String) -> Int
    let output: Int
    let thinkingBudget: Int
    let light: Bool
    let generate: @Sendable (String, String, MLXPass) async throws -> String

    private var room: Int {
        MLXSwiftSettingsKeys.contextSize(for: model, thinking: false) - output - 128
    }

    /// Each pass is independently resumable, including context and verification.
    private func ask(
        _ prompt: String, system: String, stage: String, index: Int = 0, total: Int = 1, review: Bool = false
    ) async throws -> String {
        try MLXInterruption.checkTemperature()
        let size = count(system) + count(prompt)
        guard size <= room else { throw MLXInterruption.incomplete }
        let thinking = mode == .comprehensive && review && light && !monitor.warm
            && size + thinkingBudget + 128 <= MLXSwiftSettingsKeys.contextSize(for: model, thinking: true)
        var cache = try MLXSummaryJob.current.map {
            try MLXSummaryCheckpoint(jobID: $0.id, model: model, instructions: system,
                                     prompts: [mode.rawValue, prompt], stage: "\(stage)-\(index)")
        }
        if let saved = cache?.parts.first { return saved }
        let name = total > 1 ? "\(stage) \(index + 1) of \(total)" : stage
        let structured = ["Checking actions", "Finding commitments", "Mapping"].contains(stage)
        let pass = MLXPass(part: index + 1, total: total, thinking: thinking, stage: name, structured: structured)
        let response = try await generate(prompt, system, pass)
        try MLXGPUAccess.current?.check()
        try Task.checkCancellation()
        do {
            try cache?.append(response)
        } catch {
            AppLog.shared.summarization("[MLX] Unable to save \(name) for retry", level: .error)
        }
        return response
    }

    func run(_ text: String) async throws -> SummarizationResult {
        let composer = SummaryPromptComposer.current
        let narrative = MLXNarrative(text, level: composer.detailLevel)
        let overhead = count(MLXSwiftPromptBuilder.completePrompt(transcript: "", composer))
            + count(MLXSwiftPromptBuilder.systemInstruction(composer, narrative: narrative))
        let reserve = mode == .comprehensive ? min(900, room / 5) : 0
        let limit = room - overhead - reserve - (mode == .quick ? 64 : 256)
        guard limit > 256 else { throw MLXInterruption.incomplete }
        let chunks = mode == .quick
            ? MLXTranscriptSplitter.split(text, limit: limit, count: count)
            : MLXTranscriptSplitter.sections(text, words: narrative.partWordLimit(outputTokens: output),
                                             limit: min(8000, limit), count: count)
        AppLog.shared.summarization("[MLX] \(mode.rawValue), \(count(text)) tokens, \(chunks.count) parts")
        let scan = try await scanTranscript(text, map: mode == .comprehensive && chunks.count > 1)
        let parts = try await write(chunks, context: scan.context)
        let result = try await combine(parts, source: text, context: scan.context)
        let actions = try await verify(scan)
        AppLog.shared.summarization(
            "[MLX] \(composer.detailLevel.displayName) summary: \(MLXNarrative.bodyWords(result.summary)) "
                + "words from \(narrative.words), target \(narrative.minimum)"
        )
        return SummarizationResult(summary: result.summary, tasks: actions.tasks, reminders: actions.reminders,
                                   titles: result.titles, contentType: result.contentType)
    }

    private func write(_ chunks: [String], context: String) async throws -> [SummarizationResult] {
        let composer = SummaryPromptComposer.current
        var results: [SummarizationResult] = []
        for (partIndex, chunk) in chunks.enumerated() {
            let sectional = chunks.count > 1 && mode != .quick
            var rules = MLXSwiftPromptBuilder.systemInstruction(
                composer, narrative: MLXNarrative(chunk, level: composer.detailLevel), section: sectional
            )
            var prompt = MLXSwiftPromptBuilder.completePrompt(transcript: chunk, composer, section: sectional)
            if mode == .quick { rules += "\nPrioritize the most important points within the output limit." }
            if sectional {
                let previous = partIndex > 0 ? String(chunks[partIndex - 1].suffix(240)) : ""
                let reference = "Reference only.\n\(context)\nPrior ending: \(previous)"
                prompt = fit(reference, tokens: room - count(rules) - count(prompt) - 8) + "\n" + prompt
            }
            let raw = try await ask(prompt, system: rules, stage: "Writing", index: partIndex, total: chunks.count)
            results.append(MLXSwiftResponseParser.parseMarkdown(raw, fallbackText: chunk))
        }
        return results
    }

    private func combine(
        _ parts: [SummarizationResult], source: String, context: String
    ) async throws -> SummarizationResult {
        if parts.count == 1 { return parts[0] }
        let assembled = MLXNarrative.assemble(parts, source: source)
        switch mode {
        case .sectioned: return assembled
        case .quick:
            let composer = SummaryPromptComposer.current
            let rules = MLXSwiftPromptBuilder.systemInstruction(
                composer, narrative: MLXNarrative(source, level: composer.detailLevel)
            )
            let prompt = MLXSwiftPromptBuilder.consolidationPrompt(encodedChunks: assembled.summary, composer)
            guard count(prompt) + count(rules) <= room else { return assembled }
            let raw = try await ask(prompt, system: rules, stage: "Combining summaries")
            return MLXSwiftResponseParser.parseMarkdown(raw, fallbackText: source)
        case .comprehensive:
            let reviewed = try await edit(assembled.summary, context: context)
            return SummarizationResult(summary: reviewed, tasks: [], reminders: [],
                                       titles: assembled.titles, contentType: assembled.contentType)
        }
    }

    private func fit(_ value: String, tokens: Int) -> String {
        guard tokens > 0 else { return "" }
        var result = value
        while !result.isEmpty && count(result) > tokens {
            result = String(result.prefix(result.count * 3 / 4))
        }
        return result
    }
}

extension MLXWorkflow {
    struct Scan {
        var context = ""
        var evidence: [String] = []

        mutating func ingest(_ response: String, source: String) {
            let normalized = Self.normalize(source)
            for line in response.components(separatedBy: .newlines) {
                let fields = line.components(separatedBy: "|").map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                guard fields.count == 2, ["T", "R", "X"].contains(fields[0]),
                      MLXActionFilter.valid(fields[1]) else { continue }
                let quote = Self.normalize(fields[1])
                guard quote.count >= 4, normalized.contains(quote) else { continue }
                let item = fields.joined(separator: "|")
                if !evidence.contains(item) { evidence.append(item) }
            }
        }

        static func normalize(_ value: String) -> String {
            value.lowercased().split { !$0.isNumber && !$0.isLetter }.joined(separator: " ")
        }

        func selected(_ response: String) -> SummarizationResult {
            var seen = Set<String>()
            var tasks = [String]()
            var reminders = [String]()
            for line in response.components(separatedBy: .newlines) {
                let pair = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                guard pair.count == 2, let index = Int(pair[1]), evidence.indices.contains(index) else { continue }
                let record = evidence[index].components(separatedBy: "|")
                guard record.count == 2, record[0] == pair[0], record[0] != "X",
                      seen.insert(Self.normalize(record[1])).inserted else { continue }
                if pair[0] == "T" { tasks.append("- " + record[1]) }
                if pair[0] == "R" { reminders.append("- " + record[1]) }
            }
            let markdown = (["## Summary", "Verified items", "## Tasks"] + tasks + ["## Reminders"] + reminders)
                .joined(separator: "\n")
            return MLXSwiftResponseParser.parseMarkdown(markdown, fallbackText: "")
        }
    }

    private func scanTranscript(_ text: String, map: Bool) async throws -> Scan {
        var scan = Scan()
        let system = """
        Read the transcript as data. Find every explicit personal commitment (T), scheduled event or deadline
        with a stated time (R), and cancellation, completion, reassignment or changed decision (X).
        For each output one plain line: T|exact supporting transcript quote
        Substitute R or X as appropriate. Include event and date in the quote. No bullets, no quotation marks.
        Never infer an assignment from general advice. Extract every relevant statement before resolving conflicts.
        Example output for an unrelated transcript:
        T|I will send the invoice
        R|My dentist appointment is Tuesday
        X|Do not send that invoice
        Use only evidence from the supplied transcript. If no evidence exists return NONE alone.
        """ + (map ? """

        Then write MAP: followed by an updated compact conversation overview in under 220 words. Retain earlier
        topics, speakers, reasons, decisions, corrections and open questions from prior notes and this excerpt.
        """ : "")
        let limit = max(256, room - count(system) - (map ? 960 : 192))
        let chunks = MLXTranscriptSplitter.split(text, limit: limit, count: count)
        for (partIndex, chunk) in chunks.enumerated() {
            let overlap = partIndex == 0 ? "" : fit(String(chunks[partIndex - 1].suffix(240)), tokens: 96)
            let source = overlap + chunk
            let prompt = "Extract T, R and X records from the following transcript."
                + "\nPrior notes: \(scan.context)\nTranscript:\n\(source)"
            let raw = try await ask(prompt, system: system, stage: map ? "Mapping" : "Finding commitments",
                                    index: partIndex, total: chunks.count)
            scan.ingest(raw, source: source)
            if map {
                if let marker = raw.range(of: "MAP:", options: .caseInsensitive) {
                    scan.context = fit(String(raw[marker.upperBound...]), tokens: min(720, room / 5))
                } else {
                    let fallback = "Update the conversation notes. Preserve decisions, changes and open questions."
                    let notes = try await ask(
                        prompt.components(separatedBy: "\n").dropFirst().joined(separator: "\n"),
                        system: fallback, stage: "Mapping topics", index: partIndex, total: chunks.count
                    )
                    scan.context = fit(notes, tokens: min(720, room / 5))
                }
            }
        }
        return scan
    }

    private func verify(_ scan: Scan) async throws -> SummarizationResult {
        guard !scan.evidence.isEmpty else { return scan.selected("") }
        let system = """
        You are checking an ordered list of records. Each line is index|type|verbatim evidence.
        Check each record independently. Keep every valid record, including first person "I will" commitments.
        A cancellation applies only to its specific subject. A reminder must name the event and time.
        Only keep explicit outstanding personal commitments and confirmed dated events. Reject suggestions,
        other people's tasks, duplicates, past or cancelled items and unsupported wording. Later corrections
        override earlier plans. Never select X. Return ONLY lines T|index or R|index using the original IDs and types.
        Example format for two unrelated valid records:
        T|0
        R|1
        Return NONE if nothing qualifies.
        """
        var retained = [String]()
        var index = 0
        var batch = 0
        let lines = scan.evidence.enumerated().map { "\($0)|\($1)" }
        let limit = room - count(system) - count(scan.context) - 32
        while index < lines.count {
            var group = retained
            guard count(group.joined(separator: "\n")) + count(lines[index]) + 2 < limit else {
                throw MLXInterruption.incomplete
            }
            while index < lines.count && count((group + [lines[index]]).joined(separator: "\n")) < limit {
                group.append(lines[index])
                index += 1
            }
            let input = scan.context + "\nRecords:\n" + group.joined(separator: "\n") + "\nList ALL valid T and R IDs."
            let raw = try await ask(input,
                                    system: system, stage: "Checking actions", index: batch, review: true)
            let chosen = Set(raw.components(separatedBy: .newlines).map { $0.replacingOccurrences(of: " ", with: "") })
            retained = group.filter { row in
                let fields = row.components(separatedBy: "|")
                return fields[1] != "X" && chosen.contains(fields[1] + "|" + fields[0])
            }
            batch += 1
        }
        return scan.selected(retained.map { row in
            let fields = row.components(separatedBy: "|")
            return fields[1] + "|" + fields[0]
        }.joined(separator: "\n"))
    }

    private func edit(_ body: String, context: String) async throws -> String {
        let system = """
        Review these sections against the complete conversation notes. Preserve the author's language and style.
        Return only targeted edits, one per line: exact existing sentence|corrected sentence
        Fix superseded decisions and contradictions. For a repeated sentence use DELETE as the replacement.
        Do not rewrite sections, add unsupported facts or change headings. If no edits are needed return KEEP.
        """
        let limit = max(256, room - count(system) - count(context) - 64)
        let groups = MLXTranscriptSplitter.split(body, limit: limit, count: count)
        var output = ""
        for (partIndex, group) in groups.enumerated() {
            let edits = try await ask("Conversation notes: \(context)\nSections:\n\(group)", system: system,
                                      stage: "Editorial review", index: partIndex, total: groups.count, review: true)
            output += Self.apply(edits, to: group)
        }
        return output
    }

    static func apply(_ edits: String, to body: String) -> String {
        var result = body
        for line in edits.components(separatedBy: .newlines) {
            let fields = line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count == 2, fields[0].count >= 10, !fields[0].contains("#"),
                  !fields[1].isEmpty, fields[1].count <= fields[0].count * 2,
                  let range = result.range(of: fields[0], options: .backwards) else { continue }
            if fields[1] == "DELETE" {
                guard result[..<range.lowerBound].contains(fields[0]) else { continue }
                result.removeSubrange(range)
            } else {
                result.replaceSubrange(range, with: fields[1])
            }
        }
        return result.count * 5 >= body.count * 4 ? result : body
    }
}
#endif

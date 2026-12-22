import XCTest
@testable import BisonNotes_AI

/// The MLX system instruction rides along with every request, so anything it
/// repeats from the request prompt is sent twice.
final class MLXSwiftPromptBuilderTests: XCTestCase {
    private let transcript = Array(repeating: "word", count: 1_200).joined(separator: " ")

    private var composers: [(String, SummaryPromptComposer)] {
        [
            ("default", SummaryPromptComposer(preset: .standard, detailLevel: .balanced, comedyMode: .off)),
            ("business", SummaryPromptComposer(preset: .businessMeeting, detailLevel: .balanced, comedyMode: .off)),
            ("custom", SummaryPromptComposer(
                preset: .custom,
                customText: "Only the decisions.",
                detailLevel: .balanced,
                comedyMode: .off
            )),
            ("custom meeting", SummaryPromptComposer(
                preset: .custom,
                customText: "Only the decisions.",
                recordingType: .meeting,
                detailLevel: .balanced,
                comedyMode: .off
            ))
        ]
    }

    private func occurrences(of marker: String, in text: String) -> Int {
        text.components(separatedBy: marker).count - 1
    }

    func testDetailBlockIsSentOncePerRequest() {
        for (name, composer) in composers {
            let system = MLXSwiftPromptBuilder.systemInstruction(
                composer, narrative: MLXNarrative(transcript, level: composer.detailLevel)
            )
            let requests = [
                ("complete", MLXSwiftPromptBuilder.completePrompt(transcript: transcript, composer)),
                ("consolidation", MLXSwiftPromptBuilder.consolidationPrompt(
                    encodedChunks: "Chunk 1:\nSummary:\nA plan.",
                    composer
                ))
            ]
            // The custom block names "<<<" in its preamble; count the fence line itself.
            let marker = composer.ownsSummaryFormat ? "<<<\n" : "Narrative depth:"
            XCTAssertTrue(system.contains("Narrative depth: Balanced"))
            XCTAssertFalse(system.contains("<<<\n"), "\(name): custom text belongs in the request prompt")
            XCTAssertFalse(system.contains("Recording Type:"), "\(name): the recording type rides in the detail block")
            for (kind, prompt) in requests {
                XCTAssertEqual(
                    occurrences(of: marker, in: system + prompt), 1,
                    "\(name) \(kind): the detail block must be sent exactly once"
                )
            }
        }
    }

    func testRequestDetailIsSizedToItsTranscript() {
        let composer = SummaryPromptComposer(preset: .standard, detailLevel: .balanced, comedyMode: .off)
        let complete = MLXSwiftPromptBuilder.systemInstruction(
            composer, narrative: MLXNarrative(transcript, level: .balanced)
        )
        let consolidation = MLXSwiftPromptBuilder.systemInstruction(
            composer, narrative: MLXNarrative(transcript + " " + transcript, level: .balanced)
        )
        XCTAssertTrue(complete.contains("120 narrative words"))
        XCTAssertTrue(consolidation.contains("240 narrative words"))
        let prompt = MLXSwiftPromptBuilder.completePrompt(transcript: transcript, composer)
        XCTAssertFalse(prompt.contains("Target approximately"), "Only the system sets the length")
        XCTAssertEqual(MLXNarrative.bodyWords("### Some heading\n\nTwo words."), 2)
    }

    func testSystemInstructionKeepsTheRequestOutlineSeparate() {
        let standard = MLXSwiftPromptBuilder.systemInstruction(
            SummaryPromptComposer(preset: .standard, detailLevel: .balanced, comedyMode: .off),
            narrative: MLXNarrative(transcript, level: .balanced)
        )
        XCTAssertFalse(standard.contains("Markdown"))
        XCTAssertFalse(standard.contains("selected detail level"))
        XCTAssertTrue(standard.contains("1. A summary based on what was actually discussed"))
        XCTAssertTrue(standard.contains("Follow the request's summary detail instructions"))
    }

    func testCustomPromptKeepsItsOwnershipOfTheSummary() {
        let custom = SummaryPromptComposer(
            preset: .custom,
            customText: "Only the decisions.",
            recordingType: .meeting,
            detailLevel: .balanced,
            comedyMode: .snarky
        )
        XCTAssertEqual(custom.effectiveComedyMode, .off)

        let system = MLXSwiftPromptBuilder.systemInstruction(
            custom, narrative: MLXNarrative(transcript, level: custom.detailLevel)
        )
        let complete = MLXSwiftPromptBuilder.completePrompt(transcript: transcript, custom)
        let consolidation = MLXSwiftPromptBuilder.consolidationPrompt(
            encodedChunks: "Chunk 1:\nSummary:\nA plan.",
            custom
        )
        XCTAssertTrue(system.contains("Follow the user's summary instructions for the narrative summary"))
        for prompt in [system, complete, consolidation] {
            XCTAssertFalse(prompt.contains("Summary Detail:"))
            XCTAssertFalse(prompt.contains("### 1. Overview"), "A custom prompt owns the summary's structure")
        }
        for prompt in [complete, consolidation] {
            XCTAssertTrue(prompt.contains("<<<\nOnly the decisions.\n>>>"))
            XCTAssertTrue(prompt.contains("Recording Type: Meeting (selected by the user)"))
            XCTAssertTrue(prompt.contains("## Tasks"), "Parser section headers stay")
        }
    }

    func testCustomPromptUsesSystemDepthForEachSetting() {
        for (level, minimum) in [(SummaryDetailLevel.concise, 60), (.balanced, 120), (.detailed, 180)] {
            let composer = SummaryPromptComposer(
                preset: .custom, customText: "Focus on what I learned.", detailLevel: level, comedyMode: .off
            )
            let narrative = MLXNarrative(transcript, level: level)
            let system = MLXSwiftPromptBuilder.systemInstruction(composer, narrative: narrative, section: true)
            let prompt = MLXSwiftPromptBuilder.completePrompt(transcript: transcript, composer, section: true)
            XCTAssertTrue(system.contains("\(minimum) narrative words"))
            XCTAssertTrue(system.contains("### topic heading"))
            XCTAssertTrue(system.contains(level.displayName))
            XCTAssertTrue(prompt.contains("Focus on what I learned."))
            XCTAssertFalse(prompt.contains("focus, length, structure"))
            XCTAssertTrue(composer.detailInstructions().contains("focus, length, structure"))
            XCTAssertFalse(system.contains("Focus on what I learned."))
            XCTAssertTrue(prompt.contains("## Tasks"))
            XCTAssertTrue(prompt.contains("## Reminders"))
            XCTAssertTrue(prompt.contains("## Suggested Titles"))
        }
    }

    func testLongTranscriptPreservesSectionsAndMetadata() {
        let source = Array(repeating: transcript, count: 8).joined(separator: " ")
        let narrative = MLXNarrative(source, level: .detailed)
        XCTAssertEqual(narrative.minimum, 1440)
        let limit = narrative.partWordLimit(outputTokens: 2700)
        XCTAssertLessThan(narrative.partWordLimit(outputTokens: 512), limit)
        let chunks = MLXTranscriptSplitter.split(source, limit: 8000, wordLimit: limit, count: MLXNarrative.count)
        XCTAssertEqual(chunks.joined(), source)
        XCTAssertEqual(chunks.count, 4)
        XCTAssertTrue(chunks.allSatisfy { MLXNarrative.count($0) <= limit })
        #if canImport(MLXLLM) && canImport(MLXLMCommon)
        let parts = chunks.indices.map { index in
            MLXSwiftResponseParser.parseMarkdown("""
            ## Summary
            ### Topic \(index)
            Unique details for topic \(index).
            ## Tasks
            - Call the vendor.
            ## Reminders
            - Meet Friday
            ## Suggested Titles
            - Proposal \(index)
            """, fallbackText: chunks[index])
        }
        let result = MLXNarrative.assemble(parts, source: source)
        XCTAssertEqual(result.summary, parts.map(\.summary).joined(separator: "\n\n"))
        XCTAssertEqual(result.tasks.count, 1)
        XCTAssertEqual(result.reminders.count, 1)
        XCTAssertEqual(result.titles.count, 4)
        #endif
    }

    func testScreenshotPlaceholdersAreNeverActions() {
        let examples = ["[None explicitly mentioned]", "[Empty section]", "[Empty]",
                        "None explicitly mentioned in transcript", "None mentioned in the transcript.", "No tasks."]
        for text in examples { XCTAssertFalse(MLXActionFilter.valid(text)) }
        XCTAssertTrue(MLXActionFilter.valid("Empty the dishwasher"))
        #if canImport(MLXLLM) && canImport(MLXLMCommon)
        let bullets = examples.map { "- " + $0 }.joined(separator: "\n")
        let result = MLXSwiftResponseParser.parseMarkdown("""
        ## Summary
        Budget
        ## Tasks
        \(bullets)
        - Call Maya
        ## Reminders
        \(bullets)
        - Meeting Friday
        """, fallbackText: "Budget")
        XCTAssertEqual(result.tasks.map(\.text), ["Call Maya"])
        XCTAssertEqual(result.reminders.map(\.text), ["Meeting Friday"])
        #endif
    }
}

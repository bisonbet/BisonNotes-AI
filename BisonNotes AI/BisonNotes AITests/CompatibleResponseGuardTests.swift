import XCTest
@testable import BisonNotes_AI

final class CompatibleResponseGuardTests: XCTestCase {
    func testReasoningOnlyResponseIsTerminal() {
        XCTAssertThrowsError(
            try CompatibleResponseGuard.validatedContent("<think>internal reasoning only</think>", model: "reasoning-model")
        ) { error in
            guard case SummarizationError.unusableModelResponse = error else {
                return XCTFail("Expected a typed unusable response error, got \(error)")
            }
        }
    }

    func testRepeatedOutputLoopIsTerminalBeforeParsing() {
        let loop = Array(repeating: "same phrase repeats over and over", count: 30).joined(separator: " ")
        XCTAssertThrowsError(try CompatibleResponseGuard.validatedContent(loop, model: "reasoning-model"))
    }

    func testLongUnpunctuatedInputIsBoundedBySafeChunkSizes() throws {
        let unpunctuated = String(repeating: "word ", count: 40_000)
        let chunks = try CompatibleResponseGuard.transcriptChunks(unpunctuated, model: "reasoning-model", baseURL: nil)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { TokenManager.getTokenCount($0) <= 16_000 })
    }

    func testLongTranscriptIsChunkedWithTokenManager() throws {
        let paragraph = (1...2000).map { "Sentence number \($0) contains enough detail for a useful meeting summary." }
            .joined(separator: " ")
        let chunks = try CompatibleResponseGuard.transcriptChunks(paragraph, model: "reasoning-model", baseURL: nil)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { TokenManager.getTokenCount($0) <= 16_000 })
    }
}

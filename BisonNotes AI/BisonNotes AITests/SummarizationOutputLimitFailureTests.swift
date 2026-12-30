import XCTest
@testable import BisonNotes_AI

final class SummarizationOutputLimitFailureTests: XCTestCase {
    func testOutputLimitFailureRetainsConfiguredBudgetAndReasoningContext() {
        let error = SummarizationError.responseTruncated(
            service: "Compatible API (reasoning-model)",
            tokenLimit: 2_048,
            reasoningTokens: 1_900
        )

        XCTAssertTrue(error.localizedDescription.contains("2,048-token output limit") || error.localizedDescription.contains("2048-token output limit"))
        XCTAssertTrue(error.localizedDescription.contains("1,900") || error.localizedDescription.contains("1900"))
        XCTAssertTrue(error.recoverySuggestion?.contains("Increase Max Tokens") == true)
        XCTAssertTrue(error.recoverySuggestion?.contains("shorten the transcript") == true)
    }

    func testOutputLimitFailureWithoutUsageStillHasActionableRecovery() {
        let error = SummarizationError.responseTruncated(
            service: "Google AI Studio (gemini)",
            tokenLimit: 8_192,
            reasoningTokens: nil
        )

        XCTAssertTrue(error.localizedDescription.contains("8,192-token output limit") || error.localizedDescription.contains("8192-token output limit"))
        XCTAssertTrue(error.recoverySuggestion?.contains("larger output limit") == true)
    }
}

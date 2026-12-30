import XCTest
@testable import BisonNotes_AI

final class SummaryThinkingMistralAliasTests: XCTestCase {
    func testNanoAliasesUseLowReasoningEffortAtDefaultAndLightSettings() {
        let aliases = ["Mistral 5 Nano", "mistral-5-0-nano", "NemoChonk-Nano"]

        for model in aliases {
            XCTAssertEqual(
                SummaryThinkingModelCatalog.requestOptions(
                    modelName: model,
                    engine: .openAICompatible,
                    level: .none
                ).reasoningEffort,
                "low",
                model
            )
            XCTAssertEqual(
                SummaryThinkingModelCatalog.requestOptions(
                    modelName: model,
                    engine: .openAICompatible,
                    level: .light
                ).reasoningEffort,
                "low",
                model
            )
        }
    }

    func testInklingMiniAliasesUseMinimalReasoningEffortAtDefaultAndLightSettings() {
        for model in ["Inkling-2-Mini", "inkling2-mini"] {
            XCTAssertEqual(
                SummaryThinkingModelCatalog.requestOptions(
                    modelName: model,
                    engine: .openAICompatible,
                    level: .none
                ).reasoningEffort,
                "minimal",
                model
            )
            XCTAssertEqual(
                SummaryThinkingModelCatalog.requestOptions(
                    modelName: model,
                    engine: .openAICompatible,
                    level: .light
                ).reasoningEffort,
                "minimal",
                model
            )
        }
    }
    func testManualEffortOverrideIsScopedByEndpointAndModel() {
        let key = SummaryThinkingModelCatalog.compatibleEffortOverrideKey(
            modelName: "Mistral 5 Nano",
            baseURL: "https://provider.example/v1"
        )
        UserDefaults.standard.set("high", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        XCTAssertEqual(
            SummaryThinkingModelCatalog.requestOptions(
                modelName: "Mistral 5 Nano",
                engine: .openAICompatible,
                baseURL: "https://provider.example/v1",
                level: .light
            ).reasoningEffort,
            "high"
        )
        XCTAssertEqual(
            SummaryThinkingModelCatalog.requestOptions(
                modelName: "Mistral 5 Nano",
                engine: .openAICompatible,
                baseURL: "https://other.example/v1",
                level: .light
            ).reasoningEffort,
            "low"
        )
    }

    func testManualEffortCanEnableAnUnknownCompatibleAlias() {
        let model = "custom reasoning alias"
        let endpoint = "https://provider.example/v1"
        let key = SummaryThinkingModelCatalog.compatibleEffortOverrideKey(modelName: model, baseURL: endpoint)
        UserDefaults.standard.set("low", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        XCTAssertEqual(
            SummaryThinkingModelCatalog.requestOptions(
                modelName: model,
                engine: .openAICompatible,
                baseURL: endpoint,
                level: .light
            ).reasoningEffort,
            "low"
        )
    }

}

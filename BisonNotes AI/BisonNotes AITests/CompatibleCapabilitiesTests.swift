import XCTest
@testable import BisonNotes_AI

final class CompatibleCapabilitiesTests: XCTestCase {
    private let cacheKey = "compatibleCapabilities.cache.v1"

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: cacheKey)
        super.tearDown()
    }

    func testParsesProviderMetadataAndModelAlias() {
        let data = Data(#"{"data":[{"id":"vendor/alias","supported_parameters":["reasoning_effort"],"context_length":64000,"max_output_tokens":8000,"model_info":{"model_name":"internal-name","max_input_tokens":32000}}]}"#.utf8)
        CompatibleCapabilities.ingest(data, baseURL: "https://user:secret@example.com/v1/")
        let profile = CompatibleCapabilities.resolve(model: "internal-name", baseURL: "https://example.com/v1")
        XCTAssertTrue(profile.reasoning)
        XCTAssertEqual(profile.contextLimit, 64_000)
        XCTAssertEqual(profile.outputLimit, 8_000)
        XCTAssertEqual(profile.source, "Provider")
        XCTAssertFalse(CompatibleCapabilities.needsRefresh(model: "vendor/alias", baseURL: "https://example.com/v1"))
    }

    func testRejectionVetoesAutomaticEffortButPositiveUsageAddsReasoningOnly() {
        let data = Data(#"{"data":[{"id":"m","supported_parameters":["reasoning_effort"]}]}"#.utf8)
        CompatibleCapabilities.ingest(data, baseURL: "https://example.com")
        CompatibleCapabilities.rejectEffort(model: "m", baseURL: "https://example.com")
        XCTAssertNil(CompatibleCapabilities.resolve(model: "m", baseURL: "https://example.com").effort)
        CompatibleCapabilities.observe(model: "m", baseURL: "https://example.com", reasoningTokens: 12, effort: nil)
        let profile = CompatibleCapabilities.resolve(model: "m", baseURL: "https://example.com")
        XCTAssertTrue(profile.reasoning)
        XCTAssertNil(profile.effort)
    }

    func testNegativeCacheAndBaseIsolationPersist() {
        CompatibleCapabilities.markChecked(model: "m", baseURL: "https://one.example")
        XCTAssertFalse(CompatibleCapabilities.needsRefresh(model: "m", baseURL: "https://one.example"))
        XCTAssertTrue(CompatibleCapabilities.needsRefresh(model: "m", baseURL: "https://two.example"))
        let profile = CompatibleCapabilities.resolve(model: "m", baseURL: "https://two.example")
        XCTAssertEqual(profile.source, "Unknown")
    }

    func testReasoningFlagDoesNotInventEffortAndEffortParameterDefaultsLow() {
        let data = Data(#"{"data":[{"id":"reasoner","supports_reasoning":true},{"id":"effort","supported_parameters":["reasoning_effort"]}]}"#.utf8)
        CompatibleCapabilities.ingest(data, baseURL: "https://example.com")
        XCTAssertTrue(CompatibleCapabilities.resolve(model: "reasoner", baseURL: "https://example.com").reasoning)
        XCTAssertNil(CompatibleCapabilities.resolve(model: "reasoner", baseURL: "https://example.com").effort)
        XCTAssertEqual(CompatibleCapabilities.resolve(model: "effort", baseURL: "https://example.com").effort, "low")
    }

    func testModelGroupEffortMetadataAndIDOnlySource() {
        let data = Data(#"{"data":[{"model_group":"litellm/name","model_name":"private-name","supported_openai_params":["reasoning_effort"],"supported_reasoning_efforts":["minimal","high"],"max_input_tokens":20000,"max_output_tokens":5000}]}"#.utf8)
        CompatibleCapabilities.ingest(data, baseURL: "https://example.com")
        let profile = CompatibleCapabilities.resolve(model: "private-name", baseURL: "https://example.com")
        XCTAssertEqual(profile.effort, "minimal")
        XCTAssertEqual(profile.supportedEfforts, ["minimal", "high"])
        XCTAssertEqual(profile.contextLimit, 20_000)
        XCTAssertEqual(profile.source, "Provider")
    }

    func testGenericReasoningDoesNotInventEffortAndEffortObservationIsLearned() {
        let data = Data(#"{"data":[{"id":"generic","supported_parameters":["reasoning"]}]}"#.utf8)
        CompatibleCapabilities.ingest(data, baseURL: "https://example.com")
        let generic = CompatibleCapabilities.resolve(model: "generic", baseURL: "https://example.com")
        XCTAssertTrue(generic.reasoning)
        XCTAssertNil(generic.effort)

        CompatibleCapabilities.observe(
            model: "observed", baseURL: "https://example.com", reasoningTokens: nil, effort: "minimal"
        )
        let learned = CompatibleCapabilities.resolve(model: "observed", baseURL: "https://example.com")
        XCTAssertEqual(learned.effort, "minimal")
        XCTAssertEqual(learned.source, "Learned")
    }

    func testInvalidOrOversizedLimitsAreIgnored() {
        let data = Data(#"{"data":[{"id":"limits","context_length":true,"max_output_tokens":100000001}]}"#.utf8)
        CompatibleCapabilities.ingest(data, baseURL: "https://example.com")
        let profile = CompatibleCapabilities.resolve(model: "limits", baseURL: "https://example.com")
        XCTAssertNil(profile.contextLimit)
        XCTAssertNil(profile.outputLimit)
    }

    func testExplicitNoReasoningSuppressesCatalogEffortButManualOverrideWins() {
        let model = "mistral-5-nano"
        let baseURL = "https://example.com/\(UUID().uuidString)"
        let overrideKey = SummaryThinkingModelCatalog.compatibleEffortOverrideKey(
            modelName: model,
            baseURL: baseURL
        )
        UserDefaults.standard.removeObject(forKey: overrideKey)
        defer { UserDefaults.standard.removeObject(forKey: overrideKey) }
        let data = Data(#"{"data":[{"id":"mistral-5-nano","supports_reasoning":false}]}"#.utf8)
        CompatibleCapabilities.ingest(data, baseURL: baseURL)
        let profile = CompatibleCapabilities.resolve(model: model, baseURL: baseURL)
        XCTAssertFalse(profile.reasoning)
        XCTAssertNil(profile.effort)
        XCTAssertFalse(profile.useCatalogOptions)

        UserDefaults.standard.set(
            "high",
            forKey: overrideKey
        )
        let overridden = CompatibleCapabilities.resolve(model: model, baseURL: baseURL)
        XCTAssertTrue(overridden.reasoning)
        XCTAssertEqual(overridden.effort, "high")
    }

    func testRejectedEffortKeepsReasoningHeadroomAndDisablesCatalogOptions() {
        let data = Data(#"{"data":[{"id":"m","supported_parameters":["reasoning_effort"]}]}"#.utf8)
        CompatibleCapabilities.ingest(data, baseURL: "https://example.com")
        CompatibleCapabilities.rejectEffort(model: "m", baseURL: "https://example.com")

        let profile = CompatibleCapabilities.resolve(model: "m", baseURL: "https://example.com")
        XCTAssertTrue(profile.reasoning)
        XCTAssertNil(profile.effort)
        XCTAssertFalse(profile.useCatalogOptions)
    }
}

import Foundation
import XCTest
@testable import BisonNotes_AI

final class BonsaiUpgradeTests: XCTestCase {
    private typealias Keys = MLXSwiftSettingsKeys

    func testCatalogAndFirstSetupExcludeLegacyDownloads() {
        XCTAssertEqual(Keys.recommendedModelId(forRAM: 4), "prism-ml/Ternary-Bonsai-2-2B-mlx-2bit")
        XCTAssertEqual(Keys.recommendedModelId(forRAM: 8), "prism-ml/Ternary-Bonsai-2-4B-mlx-2bit")
        XCTAssertEqual(Keys.largeModelId, "prism-ml/Ternary-Bonsai-2-9B-mlx-2bit")
        XCTAssertEqual(Keys.macModelId, "prism-ml/Ternary-Bonsai-2.5-27B-mlx-2bit")
        XCTAssertTrue(Keys.legacyIDs.allSatisfy { !Keys.canDownload($0) })
        XCTAssertEqual(Set(MLXModelOption.current.map(\.id)), Set(Keys.bonsai2IDs.filter(Keys.canDownload)))
        #if !os(macOS)
        XCTAssertFalse(Keys.canDownload(Keys.macModelId))
        XCTAssertEqual(Keys.supportedModelId(Keys.legacyMacModelId, forRAM: 32) { _ in true }, Keys.defaultModelId)
        #endif
    }

    func testDraftRequiresEligibleMacAndCurrent27B() {
        XCTAssertFalse(Keys.supportsDraft(for: Keys.legacyMacModelId, ramGB: 64))
        XCTAssertFalse(Keys.supportsDraft(for: Keys.largeModelId, ramGB: 64))
        XCTAssertFalse(Keys.supportsDraft(for: Keys.macModelId, ramGB: 16))
        #if os(macOS)
        XCTAssertTrue(Keys.supportsDraft(for: Keys.macModelId, ramGB: 24))
        #else
        XCTAssertFalse(Keys.supportsDraft(for: Keys.macModelId, ramGB: 32))
        #endif
    }

    func testRestoreRequiresLocalFilesAndEnoughMemory() {
        for id in [Keys.legacySmallModelId, Keys.legacyDefaultModelId, Keys.legacyLargeModelId] {
            XCTAssertEqual(Keys.supportedModelId(id, forRAM: 8) { $0 == id }, id)
            XCTAssertEqual(Keys.supportedModelId(id, forRAM: 8) { _ in false }, Keys.defaultModelId)
        }
        XCTAssertEqual(Keys.supportedModelId(Keys.legacyLargeModelId, forRAM: 4) { _ in true }, Keys.smallModelId)
    }

    func testMissingTemplateOrWeightsDoNotQualifyAsInstalled() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["config.json", "tokenizer.json", "tokenizer_config.json", "model.safetensors"] {
            try Data([1]).write(to: root.appendingPathComponent(name))
        }
        XCTAssertFalse(LocalMLXModels.isComplete(Keys.legacySmallModelId, at: root))
        try Data([1]).write(to: root.appendingPathComponent("chat_template.jinja"))
        XCTAssertTrue(LocalMLXModels.isComplete(Keys.legacySmallModelId, at: root))
        XCTAssertFalse(LocalMLXModels.isComplete(Keys.defaultModelId, at: root))
        try Data().write(to: root.appendingPathComponent("model.safetensors"))
        XCTAssertFalse(LocalMLXModels.isComplete(Keys.legacySmallModelId, at: root))
    }

    func testPrismSamplingSeparatesThinkingAndLegacyOverrides() throws {
        let suite = "BonsaiUpgrade.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(0.2, forKey: Keys.temperature)
        for id in [Keys.smallModelId, Keys.defaultModelId, Keys.largeModelId] {
            let standard = MLXSampling(modelID: id, thinking: false, defaults: defaults)
            XCTAssertEqual(standard.enableThinking, false)
            XCTAssertEqual(standard.temperature, 0.7)
            XCTAssertEqual(standard.topP, 0.8)
            XCTAssertEqual(standard.presencePenalty, 1.5)
            let thinking = MLXSampling(modelID: id, thinking: true, defaults: defaults)
            XCTAssertEqual(thinking.enableThinking, true)
            XCTAssertEqual(thinking.temperature, 1)
            XCTAssertEqual(thinking.topP, 0.95)
            XCTAssertEqual(thinking.presencePenalty, 1)
            for profile in [standard, thinking] {
                XCTAssertEqual(profile.topK, 20)
                XCTAssertEqual(profile.repetitionPenalty, 1)
                XCTAssertEqual(profile.penaltyWindow, 64)
            }
            XCTAssertEqual(SummaryThinkingModelCatalog.profile(modelName: id, engine: .mlxSwift).support,
                           .controllable(.mlx))
        }
        let mac = MLXSampling(modelID: Keys.macModelId, thinking: false, defaults: defaults)
        XCTAssertEqual(mac.temperature, 1)
        XCTAssertEqual(mac.topP, 0.95)
        XCTAssertEqual(mac.topK, 20)
        let legacy = MLXSampling(modelID: Keys.legacyDefaultModelId, thinking: false, defaults: defaults)
        XCTAssertEqual(legacy.temperature, 0.2)
    }

    @MainActor
    func testLegacyDownloadCannotStartOrQueue() {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: Keys.modelId)
        defer { defaults.set(saved, forKey: Keys.modelId) }
        let manager = MLXSwiftDownloadManager(downloadOperation: { _ in XCTFail("Unexpected download") })
        for id in Keys.legacyIDs {
            defaults.set(id, forKey: Keys.modelId)
            manager.startDownload()
            XCTAssertFalse(manager.isDownloading)
            XCTAssertTrue(manager.beginCacheMaintenance())
            manager.startDownload()
            XCTAssertFalse(manager.isDownloadQueued)
            manager.endCacheMaintenance()
        }
    }
}

import Foundation
import os
import XCTest
#if os(iOS) && canImport(MLX)
import Cmlx
#endif
@testable import BisonNotes_AI

@MainActor
final class MLXInferenceControlTests: XCTestCase {
    func testForegroundLossRejectsLateGrant() {
        let access = MLXGPUAccess()
        access.stop(.foregroundRequired, unlessGranted: true)
        XCTAssertFalse(access.grant())
        XCTAssertThrowsError(try access.check()) {
            XCTAssertEqual($0 as? MLXInterruption, .foregroundRequired)
        }
    }

    func testExpirationCancelsAndWaitsForWorker() async {
        let access = MLXGPUAccess()
        XCTAssertTrue(access.grant())
        access.stop(.foregroundRequired, unlessGranted: true)
        XCTAssertNil(access.interruption)
        let released = OSAllocatedUnfairLock(initialState: false)
        do {
            try await access.protect {
                defer { released.withLock { $0 = true } }
                access.stop(.gpuExpired)
                try Task.checkCancellation()
                XCTFail("Worker continued after expiration")
            }
            XCTFail("Expected a pause")
        } catch {
            XCTAssertEqual(error as? MLXInterruption, .gpuExpired)
        }
        XCTAssertTrue(released.withLock { $0 })
        XCTAssertFalse(access.grant())
    }

    func testMetalDenialDiscardsLateResult() async {
        let access = MLXGPUAccess()
        XCTAssertTrue(access.grant())
        do {
            _ = try await access.protect {
                MLXGPUAccess.current?.recordFailure("[METAL] Insufficient Permission (to submit GPU work from background)")
                return "partial output"
            }
            XCTFail("Partial output escaped")
        } catch {
            XCTAssertEqual(error as? MLXInterruption, .gpuExpired)
        }
        XCTAssertNil(MLXGPUAccess.current)
    }

    #if os(iOS) && canImport(MLX)
    func testMLXBridgeErrorInChildTaskIsRecoverable() async {
        let access = MLXGPUAccess()
        XCTAssertTrue(access.grant())
        do {
            try await access.protect {
                await Task {
                    // An empty source handle raises a recoverable error at the same
                    // C bridge as async_eval, without initializing a Metal device.
                    var destination = mlx_array_new()
                    let source = mlx_array_new()
                    defer {
                        mlx_array_free(destination)
                        mlx_array_free(source)
                    }
                    XCTAssertNotEqual(mlx_array_set(&destination, source), 0)
                }.value
            }
            XCTFail("Expected a recoverable MLX error")
        } catch {
            XCTAssertEqual(error as? MLXInterruption, .runtimeFailure)
        }
    }
    #endif

    func testOtherRuntimeErrorsAreNotPermissionFailures() {
        let access = MLXGPUAccess()
        access.recordFailure("Invalid shape")
        XCTAssertEqual(access.interruption, .runtimeFailure)
    }

    func testNominalNotifiesOnceAndOnlyResumesInForeground() {
        var interval = MLXCoolingInterval()
        XCTAssertEqual(interval.action(visibility: .background, state: .serious), .wait)
        XCTAssertEqual(interval.action(visibility: .inactive, state: .nominal), .wait)
        XCTAssertEqual(interval.action(visibility: .background, state: .nominal), .notify)
        XCTAssertEqual(interval.action(visibility: .background, state: .nominal), .wait)
        XCTAssertEqual(interval.action(visibility: .active, state: .nominal), .withdraw)
        XCTAssertEqual(interval.action(visibility: .active, state: .nominal), .resume)
        XCTAssertEqual(interval.action(visibility: .active, state: .critical), .wait)
        XCTAssertEqual(interval.action(visibility: .active, state: .nominal), .resume)
    }

    func testFairNoticeAfterThirtyObservedSecondsResetsAfterHeatOrSuspension() {
        let start = ContinuousClock.now
        var interval = MLXCoolingInterval()
        func check(_ second: Int, _ state: ProcessInfo.ThermalState = .fair) -> MLXCoolingInterval.Action {
            interval.action(visibility: .background, state: state, now: start.advanced(by: .seconds(second)))
        }
        for second in 0...30 { XCTAssertEqual(check(second), .wait) }
        XCTAssertEqual(check(31), .notify)
        interval.thermalChange()
        XCTAssertEqual(check(32, .nominal), .wait)
        XCTAssertEqual(check(33, .serious), .withdraw)
        for second in 34...64 { XCTAssertEqual(check(second), .wait) }
        XCTAssertEqual(check(65), .notify)
        XCTAssertEqual(check(100), .withdraw)
        for second in 101...130 { XCTAssertEqual(check(second), .wait) }
        XCTAssertEqual(interval.action(visibility: .active, state: .fair, now: start.advanced(by: .seconds(131))), .resume)
    }

    func testBalancedSectionBoundaries() {
        let source = String(repeating: "word ", count: 10_673)
        let parts = MLXTranscriptSplitter.sections(source, words: 2400, limit: 8000, count: MLXNarrative.count)
        XCTAssertEqual(parts.count, 5)
        XCTAssertEqual(parts.joined(), source)
    }

    func testSplitPreservesUnpunctuatedAndMultilingualInput() {
        for text in [String(repeating: "one two ", count: 20), "¿Hola? 真的！\nHello 👋", String(repeating: "a", count: 65)] {
            let parts = MLXTranscriptSplitter.split(text, limit: 8) { $0.count }
            XCTAssertTrue(parts.allSatisfy { !$0.isEmpty && $0.count <= 8 })
            XCTAssertEqual(parts.joined(), text)
        }
    }

    func testThermalGateAndTimeouts() {
        XCTAssertNoThrow(try MLXInterruption.checkTemperature(.nominal))
        XCTAssertNoThrow(try MLXInterruption.checkTemperature(.fair))
        for state in [ProcessInfo.ThermalState.serious, .critical] {
            XCTAssertThrowsError(try MLXInterruption.checkTemperature(state)) {
                XCTAssertEqual($0 as? MLXInterruption, .hot)
            }
        }
        XCTAssertNil(MLXRunMonitor.timeout(elapsed: .seconds(179), idle: nil))
        XCTAssertEqual(MLXRunMonitor.timeout(elapsed: .seconds(180), idle: nil), .stalled)
        XCTAssertNil(MLXRunMonitor.timeout(elapsed: .seconds(800), idle: .seconds(59)))
        XCTAssertEqual(MLXRunMonitor.timeout(elapsed: .seconds(800), idle: .seconds(60)), .stalled)
        XCTAssertEqual(MLXRunMonitor.timeout(elapsed: .seconds(900), idle: .zero), .timedOut)
    }

    func testThermalChangeCancelsInFlightWorkAndAwaitsRelease() async {
        let thermal = OSAllocatedUnfairLock(initialState: ProcessInfo.ThermalState.nominal)
        let released = OSAllocatedUnfairLock(initialState: false)
        let monitor = MLXRunMonitor(model: "9B", temperature: { thermal.withLock { $0 } })
        do {
            _ = try await monitor.run {
                defer { released.withLock { $0 = true } }
                thermal.withLock { $0 = .serious }
                try await Task.sleep(for: .seconds(5))
                throw MLXInterruption.incomplete
            }
            XCTFail("Expected thermal interruption")
        } catch {
            XCTAssertEqual(error as? MLXInterruption, .hot)
        }
        XCTAssertTrue(released.withLock { $0 })
    }

    func testRetryScopeAndProgress() async throws {
        let id = UUID()
        defer { MLXSummaryJob.clear(id) }
        var latest: MLXProgress?
        let job = MLXSummaryJob(id: id) { latest = $0 }
        MLXSummaryJob.setSkipThinking(true, for: id)
        XCTAssertTrue(job.skipThinking)
        XCTAssertFalse(MLXSummaryJob(id: UUID()) { _ in }.skipThinking)
        let monitor = MLXRunMonitor(model: "9B", temperature: { .nominal })
        try await MLXSummaryJob.$current.withValue(job) {
            try await monitor.begin(MLXPass(part: 2, total: 3, thinking: false, tokenLimit: 512))
            monitor.token()
            monitor.token()
            await monitor.publish()
        }
        XCTAssertEqual(latest?.tokens, 2)
        XCTAssertTrue(latest?.description.contains("2/512 tokens") == true)
        XCTAssertEqual(latest?.stage, "Part 2 of 3")
        XCTAssertEqual(latest?.fraction, 0.25)
        MLXSummaryJob.clear(id)
        XCTAssertFalse(job.skipThinking)
    }

    func testCheckpointRequiresSameJobModelAndRenderedInput() throws {
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = UUID()
        func checkpoint(_ job: UUID, model: String = "9B", text: String = "part") throws -> MLXSummaryCheckpoint {
            try MLXSummaryCheckpoint(
                jobID: job, model: model, instructions: "Summarize", prompts: [text, "another part"], directory: folder
            )
        }
        var saved = try checkpoint(id)
        try saved.append("Completed summary")
        XCTAssertEqual(try checkpoint(id).parts, ["Completed summary"])
        XCTAssertTrue(try checkpoint(UUID()).parts.isEmpty)
        XCTAssertTrue(try checkpoint(id, model: "4B").parts.isEmpty)
        XCTAssertTrue(try checkpoint(id, text: "edited").parts.isEmpty)
    }

    func testGPUResumeRequiresALifecyclePause() {
        XCTAssertTrue(MLXInterruption.foregroundRequired.shouldResumeAutomatically(leftForeground: false))
        XCTAssertTrue(MLXInterruption.gpuExpired.shouldResumeAutomatically(leftForeground: true))
        XCTAssertFalse(MLXInterruption.gpuExpired.shouldResumeAutomatically(leftForeground: false))
        XCTAssertTrue(MLXInterruption.hot.shouldResumeAutomatically(leftForeground: false))
        for failure in [MLXInterruption.runtimeFailure, .stalled, .timedOut, .incomplete] {
            XCTAssertFalse(failure.shouldResumeAutomatically(leftForeground: true))
        }
    }

    func testGPURecoveryRestoresOnlyEnabledPausesAndHonorsCancellation() async throws {
        let persistence = PersistenceController(inMemory: true)
        let manager = CoreDataManager(persistenceController: persistence)
        let context = manager.contextForTesting
        let engine = AIEngineType.mlxSwift.rawValue
        let ids = [UUID(), UUID(), UUID(), UUID()]
        defer { ids.forEach { MLXSummaryJob.clear($0) } }
        let pauses: [MLXInterruption] = [.gpuExpired, .foregroundRequired, .gpuExpired, .runtimeFailure]
        for (index, id) in ids.enumerated() {
            let entry = ProcessingJobEntry(context: context)
            entry.id = id
            entry.jobType = JobType.summarization(engine: engine).displayName
            entry.engine = engine
            entry.recordingURL = "gpu-\(index).m4a"
            entry.recordingName = "GPU fixture"
            entry.status = "Failed"
            entry.startTime = Date()
            entry.error = pauses[index].rawValue
            UserDefaults.standard.set(index != 2, forKey: "mlxCooling.\(id)")
        }
        try context.save()
        let queue = BackgroundProcessingManager.makeForTesting(coreDataManager: manager, startBackgroundWork: false)
        await queue.resumePersistedJobsForTesting()
        XCTAssertEqual(queue.coolingJobs, Set(ids.prefix(2)))
        XCTAssertNil(queue.currentJob)
        await queue.cancelJob(id: ids[0])
        XCTAssertEqual(queue.coolingJobs, [ids[1]])
        queue.setCoolingResume(ids[1], enabled: false)
        await queue.resumePersistedJobsForTesting()
        XCTAssertTrue(queue.coolingJobs.isEmpty)
        XCTAssertNil(queue.currentJob)
    }

    func testThermalStopSurvivesReloadWithoutAutomaticReplay() async throws {
        let persistence = PersistenceController(inMemory: true)
        let manager = CoreDataManager(persistenceController: persistence)
        let context = manager.contextForTesting
        let entry = ProcessingJobEntry(context: context)
        let engine = AIEngineType.mlxSwift.rawValue
        entry.id = UUID()
        entry.jobType = JobType.summarization(engine: engine).displayName
        entry.engine = engine
        entry.recordingURL = "thermal.m4a"
        entry.recordingName = "Thermal fixture"
        entry.status = "Failed"
        entry.startTime = Date()
        entry.error = MLXInterruption.hot.rawValue
        try context.save()
        let queue = BackgroundProcessingManager.makeForTesting(coreDataManager: manager, startBackgroundWork: false)
        await queue.resumePersistedJobsForTesting()
        let job = try XCTUnwrap(queue.activeJobs.first)
        XCTAssertEqual(job.activityName, "AudioProcessing-\(job.id.uuidString)")
        XCTAssertFalse(job.activityName.contains(job.recordingName))
        XCTAssertTrue(job.canRetryLocalSummary)
        XCTAssertTrue(queue.recoveryIssues.isEmpty)
        XCTAssertNil(queue.currentJob)
        XCTAssertFalse(job.withStatus(.failed("Unknown error")).canRetryLocalSummary)
        XCTAssertFalse(job.withStatus(.queued).canRetryLocalSummary)
    }
}

#if canImport(MLXLLM) && canImport(MLXLMCommon)
extension MLXInferenceControlTests {
    func testEvidenceAndCancellationAcrossExcerpts() {
        var scan = MLXWorkflow.Scan()
        scan.ingest("""
        T|I will call Sam
        T|I will send a report
        R|[Empty]|I will call Sam
        """, source: "I will call Sam.")
        scan.ingest("""
        X|Sam already called
        R|Your visit is Friday
        """, source: "Sam already called. Your visit is Friday.")
        XCTAssertEqual(scan.evidence.count, 3)
        let result = scan.selected("X|1\nT|2\nR|2\nR|2\nT|9")
        XCTAssertTrue(result.tasks.isEmpty)
        XCTAssertEqual(result.reminders.map(\.text), ["Your visit is Friday"])
    }

    func testEveryModeRecoversActionsMissingFromSections() async throws {
        #if os(iOS)
        XCTAssertEqual(MLXProcessingMode.platformDefault, .sectioned)
        #endif
        let text = "I will call Sam. " + String(repeating: "Some background. ", count: 1500)
        for mode in MLXProcessingMode.allCases {
            let stages = OSAllocatedUnfairLock(initialState: [MLXPass]())
            let workflow = MLXWorkflow(
                model: MLXSwiftSettingsKeys.largeModelId, mode: mode,
                monitor: MLXRunMonitor(model: "fixture", temperature: { .nominal }),
                count: { MLXNarrative.count($0) }, output: 2700, thinkingBudget: 8192, light: true
            ) { prompt, _, pass in
                stages.withLock { $0.append(pass) }
                if pass.title.hasPrefix("Finding") || pass.title.hasPrefix("Mapping") {
                    return "T|I will call Sam\nMAP: budget context"
                }
                if pass.title == "Checking actions" { return "T|0" }
                if pass.title.hasPrefix("Editorial") { return "KEEP" }
                if mode == .comprehensive && !prompt.contains("budget context") {
                    throw MLXInterruption.incomplete
                }
                return "## Summary\n### Budget\nWe discussed spending.\n## Tasks\n- [Empty]\n## Reminders\n- None"
            }
            let result = try await workflow.run(text)
            XCTAssertEqual(result.tasks.map(\.text), ["I will call Sam"])
            XCTAssertTrue(result.reminders.isEmpty)
            let passes = stages.withLock { $0 }
            XCTAssertEqual(passes.contains { $0.title.hasPrefix("Editorial") }, mode == .comprehensive)
            XCTAssertEqual(passes.contains { $0.thinking }, mode == .comprehensive)
            XCTAssertFalse(passes.contains { $0.title.hasPrefix("Writing") && $0.thinking })
        }
    }

    func testTargetedReviewPreservesDetails() {
        let text = "### Dates\nAdditional details that must remain intact for review. The meeting is Monday. It starts at ten. It starts at ten."
        let revised = MLXWorkflow.apply("""
        The meeting is Monday.|The meeting is Friday.
        It starts at ten.|DELETE
        """, to: text)
        XCTAssertTrue(revised.contains("Friday"))
        XCTAssertTrue(revised.contains("It starts at ten."))
    }

    func testResumeAfterHeatUsesOnlyMatchingCompletedPasses() async throws {
        let id = UUID()
        defer { MLXSummaryJob.clear(id) }
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let stop = OSAllocatedUnfairLock(initialState: true)
        let workflow = MLXWorkflow(
            model: MLXSwiftSettingsKeys.largeModelId, mode: .sectioned,
            monitor: MLXRunMonitor(model: "test"), count: { MLXNarrative.count($0) },
            output: 2700, thinkingBudget: 8192, light: false
        ) { _, _, pass in
            if pass.title.hasPrefix("Finding") {
                scans.withLock { $0 += 1 }
                return "NONE"
            }
            if stop.withLock({ $0 }) { throw MLXInterruption.hot }
            return "## Summary\nDone"
        }
        try await MLXSummaryJob.$current.withValue(MLXSummaryJob(id: id) { _ in }) {
            do {
                _ = try await workflow.run("Original transcript.")
                XCTFail("Expected heat stop")
            } catch MLXInterruption.hot {}
            stop.withLock { $0 = false }
            _ = try await workflow.run("Original transcript.")
            XCTAssertEqual(scans.withLock { $0 }, 1)
            _ = try await workflow.run("Edited transcript.")
            XCTAssertEqual(scans.withLock { $0 }, 2)
        }
    }
}
#endif

#if canImport(MLXLLM) && canImport(MLXLMCommon)
extension MLXInferenceControlTests {
    nonisolated private static func fixture(
        _ mode: MLXProcessingMode,
        generate: @escaping @Sendable (String, String, MLXPass) async throws -> String
    ) -> MLXWorkflow {
        MLXWorkflow(model: MLXSwiftSettingsKeys.largeModelId, mode: mode,
                    monitor: MLXRunMonitor(model: "fixture", temperature: { .nominal }),
                    count: { MLXNarrative.count($0) }, output: 4096,
                    thinkingBudget: 8192, light: false, generate: generate)
    }

    func testTruncatedOrRepeatedTextCannotBeSavedAsCompleted() throws {
        for (repeating, truncated, completed, reason) in [
            (true, false, true, MLXStageFailure.Reason.repetition),
            (false, true, false, .length),
            (false, false, false, .incomplete)
        ] {
            XCTAssertThrowsError(try MLXStageFailure.validatedResponse(
                "Partial", repeating: repeating, truncated: truncated, completed: completed
            )) { XCTAssertEqual($0 as? MLXStageFailure.Reason, reason) }
        }
        let valid = try MLXStageFailure.validatedResponse(
            "Complete", repeating: false, truncated: false, completed: true
        )
        XCTAssertEqual(valid, "Complete")
    }

    func testSectionedOfferIsLimitedToFailedComprehensiveJobs() {
        let job = ProcessingJob(type: .summarization(engine: AIEngineType.mlxSwift.rawValue),
                                recordingURL: URL(fileURLWithPath: "/tmp/example.m4a"),
                                recordingName: "Fixture")
        for mode in MLXProcessingMode.allCases {
            let error = MLXStageFailure(stage: "Writing", reason: .length, mode: mode)
            let failed = job.withStatus(.failed(error.localizedDescription))
            XCTAssertTrue(failed.canRetryLocalSummary)
            XCTAssertEqual(failed.offersSectioned, mode == .comprehensive)
            XCTAssertFalse(failed.stoppedForHeat)
        }
        XCTAssertFalse(job.withStatus(.cancelled).offersSectioned)
        XCTAssertFalse(job.withStatus(.failed(MLXInterruption.hot.rawValue)).offersSectioned)
    }

    func testLoopGuardRequiresSustainedPeriodicity() {
        var detector = MLXRepetitionGuard()
        for index in 0..<1024 { XCTAssertFalse(detector.repeats(index)) }
        for index in 0..<47 { XCTAssertFalse(detector.repeats(index % 6)) }
        XCTAssertTrue(detector.repeats(5))
        var sentence = MLXRepetitionGuard()
        XCTAssertTrue((0..<144).contains { sentence.repeats($0 % 36) })
    }

    func testMapRetriesSmallerPiecesInOrderWithoutLosingActionEvidence() async throws {
        let text = "I will call Sam. " + String(repeating: "Some background. ", count: 1450)
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let workflow = Self.fixture(.comprehensive) { prompt, system, pass in
            if pass.title.hasPrefix("Finding") {
                XCTAssertEqual(pass.tokenLimit, 768)
                XCTAssertFalse(system.contains("Prior notes"))
                return "T|I will call Sam"
            }
            if pass.title.hasPrefix("Mapping") {
                XCTAssertFalse(system.contains("T|"))
                XCTAssertEqual(pass.tokenLimit, 512)
                XCTAssertFalse(pass.thinking)
                calls.withLock { $0.append(pass.title) }
                if !pass.title.contains("retry") { throw MLXStageFailure.Reason.length }
                XCTAssertLessThan(MLXNarrative.count(prompt), 2200)
                if pass.title.hasSuffix("A") { return "First half" }
                XCTAssertTrue(prompt.contains("First half"))
                return "Combined notes"
            }
            if pass.title == "Checking actions" { return "T|0" }
            if pass.title.hasPrefix("Editorial") { return "KEEP" }
            XCTAssertTrue(prompt.contains("Combined notes"))
            return "## Summary\nA short section."
        }
        let result = try await workflow.run(text)
        XCTAssertEqual(result.tasks.map(\.text), ["I will call Sam"])
        XCTAssertEqual(calls.withLock { $0.count }, 3)
    }

    func testExhaustedMappingOffersSectionedAndReusesEvidence() async throws {
        let id = UUID()
        defer { MLXSummaryJob.clear(id) }
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let maps = OSAllocatedUnfairLock(initialState: 0)
        let text = String(repeating: "Source detail. ", count: 1400)
        let generate: @Sendable (String, String, MLXPass) async throws -> String = { _, _, pass in
            if pass.title.hasPrefix("Finding") {
                scans.withLock { $0 += 1 }
                return "NONE"
            }
            if pass.title.hasPrefix("Mapping") {
                maps.withLock { $0 += 1 }
                throw MLXStageFailure.Reason.repetition
            }
            return "## Summary\n### Plans\nCompleted section."
        }
        try await MLXSummaryJob.$current.withValue(MLXSummaryJob(id: id) { _ in }) {
            do {
                _ = try await Self.fixture(.comprehensive, generate: generate).run(text)
                XCTFail("Expected bounded failure")
            } catch let failure as MLXStageFailure {
                XCTAssertTrue(failure.localizedDescription.contains("Mapping"))
                XCTAssertTrue(failure.localizedDescription.hasSuffix(MLXStageFailure.fallback))
                XCTAssertFalse(failure.localizedDescription.contains("thinking"))
            }
            let result = try await Self.fixture(.sectioned, generate: generate).run(text)
            XCTAssertTrue(result.summary.contains("Completed section"))
            XCTAssertEqual(scans.withLock { $0 }, 1)
            XCTAssertEqual(maps.withLock { $0 }, 3)
        }
    }

    func testHeatDuringMappingNeverSubdividesOrChangesMode() async throws {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let workflow = Self.fixture(.comprehensive) { _, _, pass in
            if pass.title.hasPrefix("Finding") { return "NONE" }
            calls.withLock { $0 += 1 }
            throw MLXInterruption.hot
        }
        do {
            _ = try await workflow.run(String(repeating: "Detail. ", count: 3000))
            XCTFail("Expected a thermal pause")
        } catch MLXInterruption.hot {}
        XCTAssertEqual(calls.withLock { $0 }, 1)
    }

    func testShortDraftGetsOneSourceBasedRevisionAndKeepsFirstOnLimit() async throws {
        let text = String(repeating: "Some background. ", count: 350)
        for truncated in [false, true] {
            let expansions = OSAllocatedUnfairLock(initialState: 0)
            let workflow = Self.fixture(.sectioned) { prompt, _, pass in
                if pass.title.hasPrefix("Finding") { return "NONE" }
                if pass.title == "Expanding" {
                    expansions.withLock { $0 += 1 }
                    XCTAssertTrue(prompt.contains(text))
                    if truncated { throw MLXStageFailure.Reason.length }
                    return "## Summary\nThe group discussed costs and postponed a decision."
                }
                return "## Summary\nOriginal draft."
            }
            let result = try await workflow.run(text)
            XCTAssertEqual(expansions.withLock { $0 }, 1)
            XCTAssertEqual(result.summary.contains("Original draft."), truncated)
        }
    }
}
#endif

import XCTest

#if os(iOS)
@preconcurrency import AVFoundation
@testable import BisonNotes_AI

@MainActor
private final class ScriptedAudioSessionController: AudioSessionControlling {
    var category: AVAudioSession.Category = .playAndRecord
    var categoryOptions: AVAudioSession.CategoryOptions = []
    var availableInputs: [AVAudioSessionPortDescription] = []
    var preferredInput: AVAudioSessionPortDescription?
    var currentInput: AVAudioSessionPortDescription?
    var currentOutputTypes: [String] = []

    var activeCalls: [Bool] = []
    var categoryCalls: [AVAudioSession.Category] = []
    var activationErrors: [Error] = []
    var deactivationGate: RecoveryGate?
    private(set) var deactivationStarted = false
    var categoryGate: RecoveryGate?
    private(set) var categoryChangeStarted = false

    func setCategoryOffMainThread(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) async throws {
        categoryCalls.append(category)
        if let categoryGate {
            categoryChangeStarted = true
            await categoryGate.wait()
        }
        self.category = category
        categoryOptions = options
    }

    func setPreferredSampleRate(_ sampleRate: Double) throws {}

    func setPreferredIOBufferDuration(_ duration: TimeInterval) throws {}

    func setPreferredInput(_ input: AVAudioSessionPortDescription?) throws {
        preferredInput = input
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        activeCalls.append(active)
        if active, !activationErrors.isEmpty {
            throw activationErrors.removeFirst()
        }
    }

    // Records into the same script, so a test asserting on `activeCalls` does not
    // care which form the manager reached for.
    func setActiveOffMainThread(_ active: Bool, options: AVAudioSession.SetActiveOptions) async throws {
        if !active, let deactivationGate {
            deactivationStarted = true
            await deactivationGate.wait()
        }
        try setActive(active, options: options)
    }
}

@MainActor
private final class RecoveryGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private final class RecoveryTestState {
    var operationTriggers: [AudioRecoveryTrigger] = []
    var events: [String] = []
}

@MainActor
final class AudioInterruptionRecoveryTests: XCTestCase {
    private let audioSessionErrorDomain = "AVAudioSessionErrorDomain"

    func testCoordinatorRunsOneOperationAndCoalescesDuplicateRequests() async {
        let coordinator = AudioInterruptionRecoveryCoordinator()
        let gate = RecoveryGate()
        let sessionID = UUID()
        coordinator.beginRecordingSession(sessionID)
        let first = AudioRecoveryRequest(
            recordingSessionID: sessionID,
            trigger: .interruptionEnded,
            recordingURL: URL(fileURLWithPath: "/tmp/recording.m4a")
        )
        let duplicate = AudioRecoveryRequest(
            recordingSessionID: sessionID,
            trigger: .foregroundReconciliation,
            recordingURL: first.recordingURL
        )
        let state = RecoveryTestState()
        let operation: AudioInterruptionRecoveryCoordinator.Operation = { request in
            state.operationTriggers.append(request.trigger)
            await gate.wait()
            return .recovered
        }

        XCTAssertEqual(coordinator.request(first, operation: operation), .started(first.id))
        XCTAssertEqual(coordinator.request(duplicate, operation: operation), .coalesced(first.id))
        gate.release()
        await coordinator.waitForCompletion()

        XCTAssertEqual(coordinator.operationCount, 1)
        XCTAssertEqual(coordinator.coalescedRequestCount, 1)
        XCTAssertEqual(state.operationTriggers, [.interruptionEnded])
        XCTAssertEqual(coordinator.phase, .stoppedOrRecovered)
    }

    func testViewModelTransitionsOnceForDuplicateInterruptionBegin() {
        let manager = EnhancedAudioSessionManager()
        let viewModel = AudioRecorderViewModel(audioSessionManager: manager)
        let sessionID = UUID()
        viewModel.recordingSessionID = sessionID
        viewModel.recoveryCoordinator.beginRecordingSession(sessionID)
        viewModel.recordingIntentActive = true
        viewModel.isRecording = true
        let began = Notification(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ]
        )

        viewModel.handleAudioInterruption(began)
        viewModel.handleAudioInterruption(began)

        XCTAssertEqual(viewModel.interruptionTransitionCount, 1)
        if case .interrupted(.phoneCall, _) = viewModel.recordingState {
            // Expected recording-specific state transition.
        } else {
            XCTFail("The view model did not enter the interrupted state")
        }
    }

    func testCategoryChangeKeepsAnActiveRecordingOnItsCurrentRoute() {
        let viewModel = AudioRecorderViewModel()
        viewModel.isRecording = true
        viewModel.recordingState = .recording

        viewModel.handleRouteChange(reason: .categoryChange, wasUsingMicrophone: true)

        XCTAssertTrue(viewModel.isRecording)
        XCTAssertEqual(viewModel.recordingState, .recording)
        XCTAssertNil(viewModel.recordingTimer)
        XCTAssertTrue(
            viewModel.lastRouteChangeReason.contains(
                "raw: \(AVAudioSession.RouteChangeReason.categoryChange.rawValue)"
            )
        )
    }

    func testStartingRecordingTimerInvalidatesThePreviousTimer() throws {
        let viewModel = AudioRecorderViewModel()
        defer { viewModel.stopRecordingTimer() }

        viewModel.startRecordingTimer()
        let firstTimer = try XCTUnwrap(viewModel.recordingTimer)

        viewModel.startRecordingTimer()
        let replacementTimer = try XCTUnwrap(viewModel.recordingTimer)

        XCTAssertFalse(firstTimer.isValid)
        XCTAssertFalse(firstTimer === replacementTimer)
        XCTAssertTrue(replacementTimer.isValid)
    }

    func testManagerDoesNotReactToPostedInterruptionNotifications() {
        let controller = ScriptedAudioSessionController()
        let manager = EnhancedAudioSessionManager(audioSessionController: controller)
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue
            ]
        )

        XCTAssertTrue(controller.activeCalls.isEmpty)
        XCTAssertTrue(controller.categoryCalls.isEmpty)
        XCTAssertTrue(manager.currentConfiguration == nil)
    }

    func testForegroundRequestBecomesOneBoundedFollowUpAfterBackgroundDeferral() async {
        let coordinator = AudioInterruptionRecoveryCoordinator()
        let gate = RecoveryGate()
        let sessionID = UUID()
        coordinator.beginRecordingSession(sessionID)
        let background = AudioRecoveryRequest(
            recordingSessionID: sessionID,
            trigger: .unexpectedBackgroundStop,
            recordingURL: URL(fileURLWithPath: "/tmp/recording.m4a")
        )
        let foreground = AudioRecoveryRequest(
            recordingSessionID: sessionID,
            trigger: .foregroundReconciliation,
            recordingURL: background.recordingURL
        )
        let state = RecoveryTestState()
        let operation: AudioInterruptionRecoveryCoordinator.Operation = { request in
            state.operationTriggers.append(request.trigger)
            if request.trigger == .unexpectedBackgroundStop {
                await gate.wait()
                return .deferredUntilForeground
            }
            return .recovered
        }

        XCTAssertEqual(coordinator.request(background, operation: operation), .started(background.id))
        XCTAssertEqual(coordinator.request(foreground, operation: operation), .coalesced(background.id))
        gate.release()
        await coordinator.waitForCompletion()

        XCTAssertEqual(state.operationTriggers, [.unexpectedBackgroundStop, .foregroundReconciliation])
        XCTAssertEqual(coordinator.operationCount, 2)
        XCTAssertEqual(coordinator.phase, .stoppedOrRecovered)
    }

    func testCancellationInvalidatesCurrentAndStaleRequests() {
        let coordinator = AudioInterruptionRecoveryCoordinator()
        let sessionID = UUID()
        coordinator.beginRecordingSession(sessionID)
        let request = AudioRecoveryRequest(
            recordingSessionID: sessionID,
            trigger: .interruptionEnded,
            recordingURL: URL(fileURLWithPath: "/tmp/recording.m4a")
        )

        XCTAssertEqual(
            coordinator.request(request, operation: { _ in .recovered }),
            .started(request.id)
        )
		coordinator.invalidateRecordingSession(reason: "user stop")

        XCTAssertNil(coordinator.activeRequestID)
        XCTAssertEqual(coordinator.phase, .stoppedOrRecovered)
        XCTAssertEqual(
            coordinator.request(request, operation: { _ in .recovered }),
            .ignored
        )
    }

	func testActivationClassificationPreservesNSErrorEvidenceAndBoundedDisposition() {
		let insufficientPriority = NSError(
			domain: audioSessionErrorDomain,
			code: AVAudioSession.ErrorCode.insufficientPriority.rawValue
		)
        let deferFailure = AudioActivationFailure(
            error: insufficientPriority,
            attempt: 1,
            appIsBackgrounding: true
        )
        XCTAssertEqual(deferFailure.domain, audioSessionErrorDomain)
		XCTAssertEqual(deferFailure.code, AVAudioSession.ErrorCode.insufficientPriority.rawValue)
        XCTAssertEqual(deferFailure.category, .insufficientPriority)
        XCTAssertEqual(deferFailure.disposition, .deferUntilForeground)

        XCTAssertEqual(
            AudioActivationFailure.disposition(
                for: .insufficientPriority,
                attempt: 1,
                appIsBackgrounding: false
            ),
            .retry
        )
        XCTAssertEqual(
            AudioActivationFailure.disposition(
                for: .insufficientPriority,
                attempt: AudioActivationFailure.maximumActivationAttempts,
                appIsBackgrounding: false
            ),
            .fail
        )

        XCTAssertEqual(
            AudioActivationFailure.disposition(
                for: .transient,
                attempt: 1,
                appIsBackgrounding: false
            ),
            .retry
        )
        XCTAssertEqual(
            AudioActivationFailure.disposition(
                for: .transient,
                attempt: AudioActivationFailure.maximumActivationAttempts,
                appIsBackgrounding: false
            ),
            .fail
        )
    }

    /// A declined or unanswered call ends while the app is backgrounded. iOS
    /// refuses to activate a non-mixable session there (`'!int'`), so the
    /// recovery must ask for the mixable recording session or it can never
    /// resume; this is the 560557684 loop that terminated a 14-minute recording.
    func testBackgroundRecoveryActivatesAMixableSession() {
        let cannotInterruptOthers = AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue
        XCTAssertEqual(cannotInterruptOthers, 560_557_684)

        XCTAssertTrue(AudioActivationFailure.recoveryShouldMixWithOthers(
            appIsBackgrounding: true,
            previousFailureCode: nil
        ))
        XCTAssertTrue(AudioActivationFailure.recoveryShouldMixWithOthers(
            appIsBackgrounding: false,
            previousFailureCode: cannotInterruptOthers
        ))
        XCTAssertFalse(AudioActivationFailure.recoveryShouldMixWithOthers(
            appIsBackgrounding: false,
            previousFailureCode: nil
        ))
        XCTAssertFalse(AudioActivationFailure.recoveryShouldMixWithOthers(
            appIsBackgrounding: false,
            previousFailureCode: AVAudioSession.ErrorCode.isBusy.rawValue
        ))
    }

    func testMixablePreparedRecoveryIsStillARecordingSession() async throws {
        let controller = ScriptedAudioSessionController()
        let manager = EnhancedAudioSessionManager(audioSessionController: controller)

        let generation = try await manager.prepareBackgroundRecordingForRecovery(mixWithOthers: true)
        XCTAssertTrue(controller.categoryOptions.contains(.mixWithOthers))
        // Keep-alive and stale deactivation must still treat it as a recording.
        XCTAssertTrue(manager.isOwnedByRecording)

        try await manager.activatePreparedSession(for: generation)
        XCTAssertEqual(controller.activeCalls, [true])
        XCTAssertEqual(manager.currentConfiguration?.backgroundRecording, true)
        XCTAssertEqual(manager.currentConfiguration?.options.contains(.mixWithOthers), true)
        XCTAssertTrue(manager.isBackgroundRecordingEnabled)

        _ = try await manager.prepareBackgroundRecordingForRecovery(mixWithOthers: false)
        XCTAssertFalse(controller.categoryOptions.contains(.mixWithOthers))
    }

    /// A stop that lands between preparation and the end of activation must be
    /// seen after the activation await, and the live session handed back.
    func testRecoveryIntentSurvivesFromPreparationThroughActivation() async throws {
        let controller = ScriptedAudioSessionController()
        let manager = EnhancedAudioSessionManager(audioSessionController: controller)
        var stillWanted = true

        let generation = try await manager.prepareBackgroundRecordingForRecovery(
            mixWithOthers: true,
            isStillWanted: { stillWanted }
        )
        stillWanted = false

        do {
            try await manager.activatePreparedSession(for: generation)
            XCTFail("An abandoned recovery must not claim the session")
        } catch {
            XCTAssertEqual(error as? AudioSessionTransitionError, .superseded)
        }
        XCTAssertEqual(controller.activeCalls, [true, false])
        XCTAssertNil(manager.currentConfiguration)
        XCTAssertFalse(manager.isOwnedByRecording)
    }

    /// Foregrounding a recording that recovered in the background puts it back
    /// on the exclusive session without deactivating the live session.
    func testForegroundRestoresTheExclusiveSessionAfterMixableRecovery() async throws {
        let controller = ScriptedAudioSessionController()
        let manager = EnhancedAudioSessionManager(audioSessionController: controller)

        let generation = try await manager.prepareBackgroundRecordingForRecovery(mixWithOthers: true)
        // Prepared but not active: nothing is recording on the mixable session yet.
        let restoredBeforeActivation = await manager.restoreExclusiveRecordingAfterBackgroundRecovery()
        XCTAssertFalse(restoredBeforeActivation)
        try await manager.activatePreparedSession(for: generation)
        XCTAssertTrue(manager.isUsingMixableRecoveryRecording)

        let restored = await manager.restoreExclusiveRecordingAfterBackgroundRecovery()

        XCTAssertTrue(restored)
        XCTAssertFalse(controller.categoryOptions.contains(.mixWithOthers))
        XCTAssertEqual(controller.activeCalls, [true], "Restoring must not deactivate the recording session")
        XCTAssertFalse(manager.isUsingMixableRecoveryRecording)
        XCTAssertFalse(manager.isMixedAudioEnabled)
        XCTAssertTrue(manager.isOwnedByRecording)

        // Already exclusive: nothing to do.
        let restoredAgain = await manager.restoreExclusiveRecordingAfterBackgroundRecovery()
        XCTAssertFalse(restoredAgain)
    }

    func testManagerMissingConfigurationFailsAndRecoveryNeverDeactivatesAsRetryPrelude() async {
        let missingController = ScriptedAudioSessionController()
        let missingManager = EnhancedAudioSessionManager(audioSessionController: missingController)
        do {
            try await missingManager.activatePreparedSession()
            XCTFail("A manager with no configuration must not claim the session")
        } catch {
            XCTAssertEqual(error as? AudioSessionRecoveryError, .missingConfiguration)
        }
        XCTAssertTrue(missingController.activeCalls.isEmpty)

		let controller = ScriptedAudioSessionController()
		controller.activationErrors = [
			NSError(domain: audioSessionErrorDomain, code: AVAudioSession.ErrorCode.isBusy.rawValue)
		]
        let manager = EnhancedAudioSessionManager(audioSessionController: controller)
        manager.currentConfiguration = .backgroundRecording

        do {
            try await manager.activatePreparedSession()
            XCTFail("A failed activation must be reported, not swallowed")
        } catch {
            // The underlying session error reaches the recovery coordinator unchanged.
        }
        XCTAssertEqual(controller.activeCalls, [true])
        XCTAssertFalse(controller.activeCalls.contains(false))
    }

    func testStaleDeactivationCannotClearANewerAudioSessionConfiguration() async throws {
        let controller = ScriptedAudioSessionController()
        let deactivationGate = RecoveryGate()
        controller.deactivationGate = deactivationGate
        let manager = EnhancedAudioSessionManager(audioSessionController: controller)
        manager.currentConfiguration = .backgroundRecording
        manager.isConfigured = true
        manager.isBackgroundRecordingEnabled = true

        let deactivation = Task { @MainActor in
            try? await manager.deactivateSession()
        }
        while !controller.deactivationStarted {
            await Task.yield()
        }

        try await manager.configureStandardRecording()
        deactivationGate.release()
        await deactivation.value

        XCTAssertTrue(manager.isConfigured)
        XCTAssertEqual(manager.currentConfiguration?.mode.rawValue, AVAudioSession.Mode.voiceChat.rawValue)
        XCTAssertFalse(manager.isBackgroundRecordingEnabled)
        XCTAssertEqual(controller.activeCalls, [true, false])
    }

    /// Closing the player while its category change is still in flight queues
    /// the deactivation first. The playback transition must notice it was
    /// superseded before activating, or the exclusive session stays live with
    /// no player behind it and other apps' audio stays interrupted.
    func testStoppingDuringThePlaybackCategoryChangeNeverActivatesAfterTheDeactivation() async {
        await assertNoActivationAfterStopDuringCategoryChange { manager in
            try await manager.configurePlaybackSession()
        }
    }

    func testStoppingDuringTheBackgroundProcessingCategoryChangeNeverActivatesAfterTheDeactivation() async {
        await assertNoActivationAfterStopDuringCategoryChange { manager in
            try await manager.configureBackgroundProcessingSession()
        }
    }

    private func assertNoActivationAfterStopDuringCategoryChange(
        _ configure: @escaping @MainActor (EnhancedAudioSessionManager) async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let controller = ScriptedAudioSessionController()
        let categoryGate = RecoveryGate()
        controller.categoryGate = categoryGate
        let manager = EnhancedAudioSessionManager(audioSessionController: controller)

        let configuration = Task { @MainActor () -> Error? in
            do {
                try await configure(manager)
                return nil
            } catch {
                return error
            }
        }
        while !controller.categoryChangeStarted {
            await Task.yield()
        }

        try? await manager.deactivateSession()
        categoryGate.release()
        let error = await configuration.value

        XCTAssertTrue(error is AudioSessionTransitionError, "Expected the configuration to be superseded, got \(String(describing: error))", file: file, line: line)
        XCTAssertEqual(controller.activeCalls, [false], file: file, line: line)
        XCTAssertFalse(manager.isConfigured, file: file, line: line)
    }

    func testActivationOrderingIsStopFinalizeThenActivateThenContinuation() async {
        let coordinator = AudioInterruptionRecoveryCoordinator()
        let sessionID = UUID()
        coordinator.beginRecordingSession(sessionID)
        let request = AudioRecoveryRequest(
            recordingSessionID: sessionID,
            trigger: .interruptionEnded,
            recordingURL: URL(fileURLWithPath: "/tmp/recording.m4a")
        )
        let state = RecoveryTestState()
        let operation: AudioInterruptionRecoveryCoordinator.Operation = { _ in
            state.events.append("stop")
            state.events.append("finalize")
            state.events.append("activate")
            state.events.append("create-continuation")
            return .recovered
        }

        _ = coordinator.request(request, operation: operation)
        await coordinator.waitForCompletion()

        XCTAssertEqual(state.events, ["stop", "finalize", "activate", "create-continuation"])
    }

    func testEndedInterruptionIsRetainedAsFollowUpWhenTheActiveRecoveryYields() async {
        let coordinator = AudioInterruptionRecoveryCoordinator()
        let gate = RecoveryGate()
        let sessionID = UUID()
        coordinator.beginRecordingSession(sessionID)
        let recordingURL = URL(fileURLWithPath: "/tmp/recording.m4a")
        let first = AudioRecoveryRequest(
            recordingSessionID: sessionID,
            trigger: .interruptionEnded,
            recordingURL: recordingURL
        )
        let second = AudioRecoveryRequest(
            recordingSessionID: sessionID,
            trigger: .interruptionEnded,
            recordingURL: recordingURL
        )
        let state = RecoveryTestState()
        let operation: AudioInterruptionRecoveryCoordinator.Operation = { request in
            state.operationTriggers.append(request.trigger)
            guard request.id == first.id else { return .recovered }
            // A second interruption took the microphone, so the active
            // operation yields instead of burning its activation budget.
            await gate.wait()
            return .cancelled
        }

        XCTAssertEqual(coordinator.request(first, operation: operation), .started(first.id))
        XCTAssertEqual(coordinator.request(second, operation: operation), .coalesced(first.id))
        gate.release()
        await coordinator.waitForCompletion()

        XCTAssertEqual(state.operationTriggers, [.interruptionEnded, .interruptionEnded])
        XCTAssertEqual(coordinator.operationCount, 2)
        XCTAssertEqual(coordinator.phase, .stoppedOrRecovered)
    }

    /// A second interruption can begin and end while a continuation awaits its
    /// recorder or the exclusive-session category change. `.ended` clears
    /// `isInInterruption`, so the recovery fence alone still passes, and the
    /// continuation returned `.recovered` — which makes the coordinator discard
    /// the retained `.ended` request and leaves the recording interrupted with
    /// nothing left to restart it. The interruption epoch must catch it.
    func testContinuationYieldsToAnInterruptionThatBeganAndEndedDuringItsAwait() async {
        let viewModel = AudioRecorderViewModel(audioSessionManager: EnhancedAudioSessionManager())
        let sessionID = UUID()
        let recordingURL = URL(fileURLWithPath: "/tmp/recording.m4a").standardizedFileURL
        viewModel.recordingSessionID = sessionID
        viewModel.recoveryCoordinator.beginRecordingSession(sessionID)
        viewModel.recordingIntentActive = true
        viewModel.isRecording = true
        viewModel.recordingURL = recordingURL
        viewModel.recordingState = .recording

        let gate = RecoveryGate()
        let active = AudioRecoveryRequest(
            recordingSessionID: sessionID,
            trigger: .interruptionEnded,
            recordingURL: recordingURL
        )
        _ = viewModel.recoveryCoordinator.request(active) { _ in
            await gate.wait()
            return .cancelled
        }
        let epoch = viewModel.recorderStartupInterruptionEpoch
        XCTAssertTrue(viewModel.continuationStillOwnsRecovery(active, sinceInterruptionEpoch: epoch))

        viewModel.handleAudioInterruption(type: .began, shouldResume: false)
        XCTAssertFalse(
            viewModel.continuationStillOwnsRecovery(active, sinceInterruptionEpoch: epoch),
            "An interruption in progress supersedes the continuation"
        )
        viewModel.handleAudioInterruption(type: .ended, shouldResume: true)
        for _ in 0..<50 where viewModel.recoveryCoordinator.coalescedRequestCount == 0 {
            await Task.yield()
        }

        XCTAssertEqual(
            viewModel.recoveryCoordinator.coalescedRequestCount, 1,
            "The ended interruption's request is held behind the active recovery"
        )
        XCTAssertTrue(
            viewModel.isCurrentAudioRecovery(active),
            "The fence alone cannot see an interruption that has already ended"
        )
        XCTAssertFalse(
            viewModel.continuationStillOwnsRecovery(active, sinceInterruptionEpoch: epoch),
            "The epoch still shows the interruption, so the continuation yields with .cancelled"
        )

        // Stop here: the held request would run the real recovery pipeline.
        viewModel.recoveryCoordinator.cancel(reason: "test complete")
        gate.release()
        viewModel.stopInterruptionWatchdog()
    }

    /// A user can pause while the exclusive-session category change is in
    /// flight, and a paused recorder reports `isRecording == false` too. That is
    /// not an unexpected stop: recovering would start a continuation segment and
    /// resume capture the user asked to stop.
    func testUnexpectedStopRecoveryNeverResumesAUserPausedRecording() async {
        let viewModel = AudioRecorderViewModel(audioSessionManager: EnhancedAudioSessionManager())
        let sessionID = UUID()
        viewModel.recordingSessionID = sessionID
        viewModel.recoveryCoordinator.beginRecordingSession(sessionID)
        viewModel.recordingIntentActive = true
        viewModel.isRecording = true
        viewModel.recordingURL = URL(fileURLWithPath: "/tmp/recording.m4a").standardizedFileURL
        viewModel.recordingState = .paused

        await viewModel.attemptResumeAfterUnexpectedStop()

        XCTAssertEqual(viewModel.recoveryCoordinator.operationCount, 0, "No recovery starts for a paused recording")
        XCTAssertTrue(viewModel.isPaused, "The user's pause stands")
    }

    func testUnexpectedBackgroundStopIsNeverRetainedAsAFollowUp() async {
        let coordinator = AudioInterruptionRecoveryCoordinator()
        let gate = RecoveryGate()
        let sessionID = UUID()
        coordinator.beginRecordingSession(sessionID)
        let recordingURL = URL(fileURLWithPath: "/tmp/recording.m4a")
        let ended = AudioRecoveryRequest(
            recordingSessionID: sessionID,
            trigger: .interruptionEnded,
            recordingURL: recordingURL
        )
        let backgroundStop = AudioRecoveryRequest(
            recordingSessionID: sessionID,
            trigger: .unexpectedBackgroundStop,
            recordingURL: recordingURL
        )
        let state = RecoveryTestState()
        let operation: AudioInterruptionRecoveryCoordinator.Operation = { request in
            state.operationTriggers.append(request.trigger)
            await gate.wait()
            return .cancelled
        }

        _ = coordinator.request(ended, operation: operation)
        XCTAssertEqual(coordinator.request(backgroundStop, operation: operation), .coalesced(ended.id))
        gate.release()
        await coordinator.waitForCompletion()

        XCTAssertEqual(state.operationTriggers, [.interruptionEnded])
        XCTAssertEqual(coordinator.operationCount, 1)
    }

    func testUnknownActivationErrorsUseTheirOwnShortBound() {
        let unmapped = NSError(domain: audioSessionErrorDomain, code: -99999)
        XCTAssertEqual(AudioActivationFailure.category(for: unmapped), .unknown)
        XCTAssertLessThan(
            AudioActivationFailure.maximumUnknownActivationAttempts,
            AudioActivationFailure.maximumActivationAttempts
        )
        XCTAssertEqual(
            AudioActivationFailure.disposition(
                for: .unknown,
                attempt: 1,
                appIsBackgrounding: false
            ),
            .retry
        )
        XCTAssertEqual(
            AudioActivationFailure.disposition(
                for: .unknown,
                attempt: AudioActivationFailure.maximumUnknownActivationAttempts,
                appIsBackgrounding: false
            ),
            .fail
        )
        // The transient budget is deliberately longer, so the short bound is
        // the unknown category's own and not a shared cap.
        XCTAssertEqual(
            AudioActivationFailure.disposition(
                for: .transient,
                attempt: AudioActivationFailure.maximumUnknownActivationAttempts,
                appIsBackgrounding: false
            ),
            .retry
        )
    }

    func testEndedWithoutResumeOptionRequestsPreservationInsteadOfReacquisition() {
        XCTAssertEqual(
            AudioRecorderViewModel.recoveryTrigger(forInterruptionEndedWithResumeOption: true),
            .interruptionEnded
        )
        XCTAssertEqual(
            AudioRecorderViewModel.recoveryTrigger(forInterruptionEndedWithResumeOption: false),
            .interruptionEndedWithoutResume
        )
    }

    func testStalledInterruptionWatchdogStaysDeferredWhileACallIsActive() async {
        let manager = EnhancedAudioSessionManager()
        let viewModel = AudioRecorderViewModel(audioSessionManager: manager)
        let sessionID = UUID()
        let startedAt = Date()
        let recordingURL = URL(fileURLWithPath: "/tmp/recording.m4a")
        viewModel.recordingSessionID = sessionID
        viewModel.recoveryCoordinator.beginRecordingSession(sessionID)
        viewModel.recordingIntentActive = true
        viewModel.isInInterruption = true
        viewModel.interruptionEndHandled = false
        viewModel.interruptionRecordingURL = recordingURL
        viewModel.recordingState = .interrupted(reason: .phoneCall, startedAt: startedAt)
        viewModel.callInterruptionTracker.observeStart(id: UUID(), at: startedAt)

        await viewModel.reconcileStalledInterruption(startedAt: startedAt)
        viewModel.stopInterruptionWatchdog()

        XCTAssertTrue(viewModel.isInInterruption)
        XCTAssertFalse(viewModel.interruptionEndHandled)
        XCTAssertTrue(viewModel.callInterruptionTracker.hasActiveCalls)
        if case .interrupted = viewModel.recordingState {
            // The recording stays parked until the call actually ends.
        } else {
            XCTFail("The watchdog reconciled a recording while a call was still active")
        }
    }

    /// Unanswered call sent to Live Voicemail while backgrounded: the ring's
    /// interruption ends (with `.shouldResume`) while CallKit still reports the
    /// call, and the call itself ends seconds later. The `.ended` must be held
    /// and replayed by the call's end; dropping it left the recording stopped
    /// until the user opened the app.
    func testInterruptionEndedDuringAnActiveCallIsReplayedWhenTheCallEndsInBackground() async {
        let viewModel = AudioRecorderViewModel(audioSessionManager: EnhancedAudioSessionManager())
        let sessionID = UUID()
        let callID = UUID()
        let interruptionStartedAt = Date().addingTimeInterval(-25)
        let callStartedAt = Date().addingTimeInterval(-5)
        viewModel.recordingSessionID = sessionID
        viewModel.recoveryCoordinator.beginRecordingSession(sessionID)
        viewModel.recordingIntentActive = true
        viewModel.appIsBackgrounding = true
        viewModel.isInInterruption = true
        viewModel.interruptionEndHandled = false
        viewModel.interruptionRecordingURL = URL(fileURLWithPath: "/tmp/recording.m4a")
        viewModel.recordingState = .interrupted(reason: .phoneCall, startedAt: interruptionStartedAt)
        viewModel.callInterruptionTracker.observeStart(id: callID, at: callStartedAt)

        viewModel.handleAudioInterruption(type: .ended, shouldResume: true)

        XCTAssertEqual(viewModel.pendingInterruptionEndShouldResume, true, "The ended event is held, not dropped")
        XCTAssertTrue(viewModel.isInInterruption)
        XCTAssertFalse(viewModel.interruptionEndHandled)

        let startedAt = viewModel.callInterruptionTracker.observeEnd(id: callID)
        await viewModel.handleCallEnded(callStartedAt: startedAt, endedAt: Date())
        viewModel.stopInterruptionWatchdog()

        XCTAssertNil(viewModel.pendingInterruptionEndShouldResume)
        XCTAssertTrue(viewModel.interruptionEndHandled, "The call's end replayed the held event")
        XCTAssertFalse(viewModel.isInInterruption)
        XCTAssertNil(viewModel.deferredCallDuration, "A short call resumes without the long-call prompt")
    }

    /// Without a held `.ended`, a background call end still defers to the
    /// interruption-ended and foreground handlers, as before.
    func testBackgroundCallEndWithoutAHeldInterruptionEndStillDefers() async {
        let viewModel = AudioRecorderViewModel(audioSessionManager: EnhancedAudioSessionManager())
        let sessionID = UUID()
        viewModel.recordingSessionID = sessionID
        viewModel.recoveryCoordinator.beginRecordingSession(sessionID)
        viewModel.recordingIntentActive = true
        viewModel.appIsBackgrounding = true
        viewModel.isInInterruption = true
        viewModel.interruptionEndHandled = false
        viewModel.interruptionRecordingURL = URL(fileURLWithPath: "/tmp/recording.m4a")
        viewModel.recordingState = .interrupted(reason: .phoneCall, startedAt: Date().addingTimeInterval(-7))

        await viewModel.handleCallEnded(callStartedAt: nil, endedAt: Date())

        XCTAssertNotNil(viewModel.deferredCallDuration)
        XCTAssertTrue(viewModel.isInInterruption)
        XCTAssertFalse(viewModel.interruptionEndHandled)
    }

    /// A reclaim task is suspended across validation and export, and the parked
    /// entry is deliberately left on disk until its save lands. A second
    /// superseded session therefore reads the same entry again — and used to
    /// launch a second task for it, merging the same segments twice and inserting
    /// a duplicate row for one recording.
    @MainActor
    func testASecondPassCannotClaimAReclaimAlreadyInFlight() {
        let viewModel = AudioRecorderViewModel()

        XCTAssertTrue(viewModel.reserveReclaim(forKey: "parked.m4a"), "The first pass owns the reclaim")
        XCTAssertFalse(
            viewModel.reserveReclaim(forKey: "parked.m4a"),
            "A second pass must leave the entry to the task already running"
        )
        XCTAssertTrue(
            viewModel.reserveReclaim(forKey: "other.m4a"),
            "A different parked recovery is independent"
        )

        // A reclaim that did not persist leaves its segments for the next pass,
        // which has to be able to claim them.
        viewModel.releaseReclaim(forKey: "parked.m4a")
        XCTAssertTrue(viewModel.reserveReclaim(forKey: "parked.m4a"))
    }

    /// The foreground recovery check reads the same parked entry a superseded
    /// session's reclaim is still working through — that pass keeps its snapshot
    /// on disk until its save lands. Without sharing the reservation, both would
    /// merge the same segments and insert the same recording twice.
    @MainActor
    func testTheForegroundReclaimYieldsToAnInFlightOne() async throws {
        let parked = try makeParkedRecovery(named: "test-inflight-parked.m4a")
        defer { parked.cleanUp() }

        XCTAssertTrue(
            parked.viewModel.reserveReclaim(forKey: parked.key),
            "Stands in for the superseded-session pass already owning this entry"
        )

        let didReclaim = await parked.viewModel.reclaimDeferredRecoverySegmentsIfNeeded()

        XCTAssertFalse(didReclaim, "The foreground pass must leave a reserved entry alone")
        XCTAssertNil(
            parked.viewModel.recordingURL,
            "Live recording state must not be pointed at another pass's segments"
        )
        XCTAssertTrue(parked.viewModel.recordingSegments.isEmpty)
    }

    /// The pass that does claim the entry keeps the reservation rather than
    /// releasing it on the way out. It still has to inspect the container and
    /// query the database before it can set `recordingBeingProcessed`, and an
    /// entry left unowned across those awaits is one that a recording started in
    /// the meantime reclaims and saves a second time.
    @MainActor
    func testAReclaimedEntryStaysReservedForTheUnprocessedPass() async throws {
        let parked = try makeParkedRecovery(named: "test-handover-parked.m4a")
        defer { parked.cleanUp() }

        let didReclaim = await parked.viewModel.reclaimDeferredRecoverySegmentsIfNeeded()

        XCTAssertTrue(didReclaim, "A free parked entry is reclaimed")
        XCTAssertEqual(parked.viewModel.recordingURL, parked.url)
        XCTAssertFalse(
            parked.viewModel.reserveReclaim(forKey: parked.key),
            "The entry stays owned until the unprocessed-recording pass releases it"
        )

        parked.viewModel.releaseHandedOverReclaim()

        XCTAssertTrue(
            parked.viewModel.reserveReclaim(forKey: parked.key),
            "Once that pass is over the entry is claimable again"
        )
    }

    /// One parked single-segment recovery on disk, with the view model that can
    /// reclaim it. `reclaimDeferredRecoverySegmentsIfNeeded` reads the snapshot
    /// file, so a test that writes none never reaches the reservation at all.
    private struct ParkedRecoveryFixture {
        let viewModel: AudioRecorderViewModel
        let url: URL
        let snapshotURL: URL
        var key: String { url.lastPathComponent }

        func cleanUp() {
            for url in [url, snapshotURL] {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    @MainActor
    private func makeParkedRecovery(named filename: String) throws -> ParkedRecoveryFixture {
        let documents = try XCTUnwrap(
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        )
        let snapshotURL = documents.appendingPathComponent("deferred-recovery.json")
        let url = documents.appendingPathComponent(filename)
        try Data("audio".utf8).write(to: url)
        try? FileManager.default.removeItem(at: snapshotURL)

        let viewModel = AudioRecorderViewModel()
        viewModel.persistRecoverySnapshot(
            segments: [url],
            mainRecordingURL: url,
            currentSegmentIndex: 0
        )
        return ParkedRecoveryFixture(viewModel: viewModel, url: url, snapshotURL: snapshotURL)
    }

    func testParkedRecoverySnapshotsDoNotOverwriteEachOther() throws {
        let documents = try XCTUnwrap(
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        )
        let snapshotURL = documents.appendingPathComponent("deferred-recovery.json")
        let firstMain = documents.appendingPathComponent("test-parked-a.m4a")
        let secondMain = documents.appendingPathComponent("test-parked-b.m4a")
        for url in [firstMain, secondMain] {
            try Data("audio".utf8).write(to: url)
        }
        defer {
            for url in [firstMain, secondMain, snapshotURL] {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let manager = EnhancedAudioSessionManager()
        let viewModel = AudioRecorderViewModel(audioSessionManager: manager)
        try? FileManager.default.removeItem(at: snapshotURL)

        // Session A parks its segment, then session B — which superseded it —
        // parks its own. B's write must not erase A's only durable pointer.
        viewModel.persistRecoverySnapshot(
            segments: [firstMain],
            mainRecordingURL: firstMain,
            currentSegmentIndex: 0
        )
        viewModel.persistRecoverySnapshot(
            segments: [secondMain],
            mainRecordingURL: secondMain,
            currentSegmentIndex: 0
        )

        XCTAssertEqual(
            try parkedMainFilenames(at: snapshotURL),
            ["test-parked-a.m4a", "test-parked-b.m4a"]
        )

        // Retiring one entry leaves the other reachable.
        viewModel.clearDeferredRecoverySnapshot(forKey: "test-parked-a.m4a")
        XCTAssertEqual(try parkedMainFilenames(at: snapshotURL), ["test-parked-b.m4a"])

        viewModel.clearDeferredRecoverySnapshotEntries(containing: secondMain)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.path))
    }

    func testSavingOneSegmentDoesNotRetireAMultiSegmentTrail() throws {
        let documents = try XCTUnwrap(
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        )
        let snapshotURL = documents.appendingPathComponent("deferred-recovery.json")
        let main = documents.appendingPathComponent("test-multi.m4a")
        let second = documents.appendingPathComponent("test-multi_seg1.m4a")
        for url in [main, second] {
            try Data("audio".utf8).write(to: url)
        }
        defer {
            for url in [main, second, snapshotURL] {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let manager = EnhancedAudioSessionManager()
        let viewModel = AudioRecorderViewModel(audioSessionManager: manager)
        try? FileManager.default.removeItem(at: snapshotURL)
        viewModel.persistRecoverySnapshot(
            segments: [main, second],
            mainRecordingURL: main,
            currentSegmentIndex: 1
        )

        // Saving a later segment on its own does not finish this recording:
        // the earlier audio still needs the trail to be merged.
        viewModel.clearDeferredRecoverySnapshotEntries(containing: second)
        XCTAssertEqual(try parkedMainFilenames(at: snapshotURL), ["test-multi.m4a"])

        // Saving the merge target does finish it.
        viewModel.clearDeferredRecoverySnapshotEntries(containing: main)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.path))
    }

    private func parkedMainFilenames(at snapshotURL: URL) throws -> [String] {
        let data = try Data(contentsOf: snapshotURL)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let entries = try XCTUnwrap(object?["entries"] as? [[String: Any]])
        return entries.compactMap { $0["mainRecordingFilename"] as? String }.sorted()
    }

    func testReclaimedRecordingIsNamedFromItsOwnCaptureDate() {
        let captured = Date(timeIntervalSince1970: 1_700_000_000)
        let name = AudioRecorderViewModel.appRecordingDisplayName(capturedAt: captured)
        XCTAssertTrue(name.hasPrefix("apprecording-"))
        // The successor session's start time must not be able to produce this.
        XCTAssertNotEqual(
            name,
            AudioRecorderViewModel.appRecordingDisplayName(capturedAt: Date())
        )
    }

    func testCallKitCorrelationClearsOnlyMatchingUUIDAndFallsBackToInterruptionTime() {
        var tracker = CallInterruptionTracker()
        let firstID = UUID()
        let secondID = UUID()
        let firstStart = Date(timeIntervalSince1970: 100)
        let secondStart = Date(timeIntervalSince1970: 200)
        tracker.observeStart(id: firstID, at: firstStart)
        tracker.observeStart(id: secondID, at: secondStart)

        XCTAssertEqual(tracker.observeEnd(id: firstID), firstStart)
        XCTAssertNil(tracker.starts[firstID])
        XCTAssertEqual(tracker.starts[secondID], secondStart)
        XCTAssertEqual(tracker.observeEnd(id: secondID), secondStart)
        XCTAssertTrue(tracker.starts.isEmpty)

        let interruptionStart = Date(timeIntervalSince1970: 300)
        let endedAt = Date(timeIntervalSince1970: 342)
        XCTAssertEqual(
            CallInterruptionDuration.seconds(
                callStartedAt: nil,
                interruptionStartedAt: interruptionStart,
                endedAt: endedAt
            ),
            42
        )
    }
}
#endif

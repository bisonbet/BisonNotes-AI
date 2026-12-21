//
//  MacRecordingReliabilityTests.swift
//  BisonNotes AITests
//

import Foundation
import CoreMedia
import XCTest
@testable import BisonNotes_AI

final class MacRecordingReliabilityTests: XCTestCase {
    func testDelayedEchoSuppressorCancelsReferenceCopyAndPreservesNearSpeech() {
        var reference: [Float] = []
        for index in 0..<4_000 {
            let phase = Double(index)
            reference.append(Float(sin(phase * 0.071) * 0.32 + sin(phase * 0.019) * 0.12))
        }
        let delay = 137
        let nearSpeech = (0..<4_000).map { index in
            index > 1_400 && index < 2_700 ? Float(sin(Double(index) * 0.113) * 0.08) : 0
        }
        let microphone = (0..<4_000).map { index -> Float in
            let echo = index >= delay ? reference[index - delay] * 0.35 : 0
            return echo + nearSpeech[index]
        }

        let result = DelayedEchoSuppressor.suppress(
            microphone: microphone,
            reference: reference,
            maximumDelaySamples: 250
        )

        XCTAssertEqual(result.estimatedDelay, delay)
        XCTAssertGreaterThan(result.correlation, 0.82)
        let echoBefore = (0..<1_200).reduce(Float.zero) { $0 + microphone[$1] * microphone[$1] }
        let echoAfter = (0..<1_200).reduce(Float.zero) { $0 + result.samples[$1] * result.samples[$1] }
        XCTAssertLessThan(echoAfter, echoBefore * 0.15)
        let nearBefore = (1_500..<2_600).reduce(Float.zero) { $0 + nearSpeech[$1] * nearSpeech[$1] }
        let nearAfter = (1_500..<2_600).reduce(Float.zero) {
            let residual = result.samples[$1] - nearSpeech[$1]
            return $0 + residual * residual
        }
        XCTAssertLessThan(nearAfter, nearBefore * 0.15)
    }

    func testDelayedEchoSuppressorLeavesUnrelatedAudioUntouched() {
        let reference = (0..<2_000).map { Float(sin(Double($0) * 0.071)) }
        let unrelated = (0..<2_000).map { Float(cos(Double($0) * 0.037) * 0.2) }

        let result = DelayedEchoSuppressor.suppress(
            microphone: unrelated,
            reference: reference,
            maximumDelaySamples: 200
        )

        XCTAssertEqual(result.samples, unrelated)
        XCTAssertEqual(result.appliedGain, 0)
    }

    func testDelayedEchoSuppressorFindsSeededBroadbandNonMultipleLag() {
        var state: UInt64 = 0x4D595DF4D0F33173
        let reference = (0..<8_192).map { _ -> Float in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Float(Double((state >> 32) & 0xFFFF) / 32_768.0 - 1.0)
        }
        let delay = 137
        let microphone = (0..<(reference.count + delay)).map { index -> Float in
            guard index >= delay else { return 0 }
            return reference[index - delay] * 0.4
        }

        let result = DelayedEchoSuppressor.suppress(
            microphone: microphone,
            reference: reference,
            maximumDelaySamples: 250
        )

        XCTAssertEqual(result.estimatedDelay, delay)
        XCTAssertGreaterThan(result.correlation, 0.99)
        XCTAssertLessThan(result.appliedGain, 0.41)
        XCTAssertGreaterThan(result.appliedGain, 0.39)
    }

    func testDelayedEchoSuppressorReducesEchoDuringComparableBroadbandDoubleTalk() {
        func noise(count: Int, seed: UInt64) -> [Float] {
            var state = seed
            return (0..<count).map { _ in
                state = state &* 6_364_136_223_846_793_005 &+ 1
                return Float(Double((state >> 32) & 0xFFFF) / 32_768.0 - 1.0)
            }
        }

        let reference = noise(count: 8_192, seed: 0x4D595DF4D0F33173)
        let nearSpeech = noise(count: 8_192, seed: 0x123456789ABCDEF0).map { $0 * 0.12 }
        let delay = 137
        let echoGain: Float = 0.12
        let microphone = (0..<(reference.count + delay)).map { index -> Float in
            guard index >= delay else { return 0 }
            return reference[index - delay] * echoGain + nearSpeech[index - delay]
        }

        let result = DelayedEchoSuppressor.suppress(
            microphone: microphone,
            reference: reference,
            maximumDelaySamples: 250
        )

        XCTAssertEqual(result.estimatedDelay, delay)
        XCTAssertGreaterThan(result.correlation, 0.55)
        let echoBefore = (0..<reference.count).reduce(Float.zero) { total, index in
            let echo = reference[index] * echoGain
            return total + echo * echo
        }
        let echoAfter = (0..<reference.count).reduce(Float.zero) { total, index in
            let residual = result.samples[index + delay] - nearSpeech[index]
            return total + residual * residual
        }
        XCTAssertLessThan(echoAfter, echoBefore * 0.25)
        let nearBefore = nearSpeech.reduce(Float.zero) { $0 + $1 * $1 }
        let nearAfter = (0..<nearSpeech.count).reduce(Float.zero) { total, index in
            let residual = result.samples[index + delay] - reference[index] * (echoGain - result.appliedGain)
            return total + residual * residual
        }
        XCTAssertGreaterThan(nearAfter, nearBefore * 0.75)
        XCTAssertLessThan(nearAfter, nearBefore * 1.25)
    }

	func testRecordingInputSelectionPreservesPreferenceThenTriesMeetingBridge() {
		let candidates = [
			MacRecordingInputCandidate(deviceID: 7, name: "MacBook Microphone"),
			MacRecordingInputCandidate(deviceID: 9, name: "ZoomAudioDevice"),
			MacRecordingInputCandidate(deviceID: 5, name: "Poly Sync 10")
		]

		XCTAssertEqual(
			MacRecordingInputSelection.orderedDeviceIDs(
				preferredDeviceID: 7,
				defaultDeviceID: 5,
				available: candidates
			),
			[7, 5, 9]
		)
	}

	func testRecordingInputSelectionRetainsDefaultWhenDiscoveryIsTemporarilyBehind() {
		XCTAssertEqual(
			MacRecordingInputSelection.orderedDeviceIDs(
				preferredDeviceID: 11,
				defaultDeviceID: 13,
				available: []
			),
			[13]
		)
	}

	/// A microphone that just stopped producing audio must not be retried, or the
	/// fallback would keep picking the device that is already failing.
	func testFailedInputIsExcludedFromItsOwnRetry() {
		XCTAssertEqual(
			MacRecordingInputSelection.excludedDeviceID(
				currentInputDeviceID: 7,
				trigger: .currentInputFailed
			),
			7
		)
	}

	/// Core Audio can reuse a device ID when a microphone is plugged back in, and
	/// the failure path never clears the ID the recording was bound to. Carrying
	/// the exclusion into the reconnection filtered the returning microphone out of
	/// its own recovery, leaving a recording with no other input stuck in
	/// `waitingForMicrophone` for the rest of the session.
	func testReconnectedInputIsNotExcludedFromRecovery() {
		XCTAssertNil(
			MacRecordingInputSelection.excludedDeviceID(
				currentInputDeviceID: 7,
				trigger: .deviceBecameAvailable
			)
		)
	}

	/// With nothing excluded, a returning microphone is a candidate again even when
	/// it is the only input present — the case that used to strand the recording.
	func testSoleReconnectedMicrophoneRemainsACandidate() {
		let excluded = MacRecordingInputSelection.excludedDeviceID(
			currentInputDeviceID: 7,
			trigger: .deviceBecameAvailable
		)
		let candidates = MacRecordingInputSelection.orderedDeviceIDs(
			preferredDeviceID: 7,
			defaultDeviceID: 7,
			available: [MacRecordingInputCandidate(deviceID: 7, name: "MacBook Microphone")]
		)

		XCTAssertEqual(candidates.filter { $0 != excluded }, [7])
	}

	func testSystemAudioStartupGateReleasesExactlyOnceForMicrophoneWrite() {
		var gate = MacSystemAudioStartupGate()
		let sessionID = UUID()
		let startedAt = Date(timeIntervalSince1970: 10)
		gate.begin(sessionID: sessionID, at: startedAt)

		let release = gate.release(
			sessionID: sessionID,
			reason: .microphoneFirstWrite,
			at: startedAt.addingTimeInterval(0.25)
		)

		XCTAssertEqual(release?.reason, .microphoneFirstWrite)
		XCTAssertEqual(release?.elapsed, 0.25)
		XCTAssertNil(
			gate.release(
				sessionID: sessionID,
				reason: .safetyTimeout,
				at: startedAt.addingTimeInterval(1.5)
			)
		)
	}

	func testSystemAudioStartupGateTimeoutWinsRaceExactlyOnce() {
		var gate = MacSystemAudioStartupGate()
		let sessionID = gate.begin(at: Date(timeIntervalSince1970: 20))

		XCTAssertEqual(
			gate.release(
				sessionID: sessionID,
				reason: .safetyTimeout,
				at: Date(timeIntervalSince1970: 21.5)
			)?.reason,
			.safetyTimeout
		)
		XCTAssertNil(
			gate.release(
				sessionID: sessionID,
				reason: .microphoneFirstWrite,
				at: Date(timeIntervalSince1970: 21.5)
			)
		)
	}

	func testSystemAudioStartupGateRejectsStaleSessionTimeout() {
		var gate = MacSystemAudioStartupGate()
		let staleSessionID = gate.begin(at: Date(timeIntervalSince1970: 30))
		let currentSessionID = gate.begin(at: Date(timeIntervalSince1970: 31))

		XCTAssertNil(
			gate.release(
				sessionID: staleSessionID,
				reason: .safetyTimeout,
				at: Date(timeIntervalSince1970: 32)
			)
		)
		XCTAssertEqual(gate.activeSessionID, currentSessionID)
		XCTAssertNil(gate.releaseReason)
	}

	func testInitialSystemAudioGateDoesNotDoubleSubtractTime() throws {
		var timeline = MacSystemAudioTimeline(initiallyPaused: true)
		XCTAssertNil(timeline.adjustment(for: CMTime(seconds: 10, preferredTimescale: 48_000)))

		timeline.setPaused(false, at: CMTime(seconds: 11.5, preferredTimescale: 48_000))
		let first = try XCTUnwrap(
			timeline.adjustment(for: CMTime(seconds: 11.5, preferredTimescale: 48_000))
		)
		let second = try XCTUnwrap(
			timeline.adjustment(for: CMTime(seconds: 11.6, preferredTimescale: 48_000))
		)

		XCTAssertTrue(first.startsWriterSession)
		XCTAssertEqual(first.presentationTime.seconds, 0, accuracy: 0.000_001)
		XCTAssertEqual(second.presentationTime.seconds, 0.1, accuracy: 0.000_001)
		XCTAssertEqual(timeline.accumulatedPausedDuration.seconds, 0, accuracy: 0.000_001)
	}

	func testOrdinarySystemAudioPauseIsRemovedFromTimeline() throws {
		var timeline = MacSystemAudioTimeline()
		_ = try XCTUnwrap(timeline.adjustment(for: CMTime(seconds: 10, preferredTimescale: 48_000)))
		_ = try XCTUnwrap(timeline.adjustment(for: CMTime(seconds: 11, preferredTimescale: 48_000)))

		timeline.setPaused(true, at: CMTime(seconds: 12, preferredTimescale: 48_000))
		XCTAssertNil(timeline.adjustment(for: CMTime(seconds: 12, preferredTimescale: 48_000)))
		timeline.setPaused(false, at: CMTime(seconds: 14, preferredTimescale: 48_000))
		let resumed = try XCTUnwrap(
			timeline.adjustment(for: CMTime(seconds: 14, preferredTimescale: 48_000))
		)

		XCTAssertEqual(resumed.presentationTime.seconds, 2, accuracy: 0.000_001)
		XCTAssertEqual(timeline.accumulatedPausedDuration.seconds, 2, accuracy: 0.000_001)
	}

	func testDelayedMicrophoneStartsAtItsSystemAudioOffset() {
		let startTime = MacAudioMixTiming.microphoneStartTime(for: 3.25)

		XCTAssertEqual(startTime.seconds, 3.25, accuracy: 0.000_001)
	}

	func testMeetingMixPreservesTheLaterTrackEnd() {
		let systemDuration = CMTime(seconds: 12, preferredTimescale: 48_000)
		let microphoneEndTime = CMTime(seconds: 10, preferredTimescale: 48_000)

		XCTAssertEqual(
			MacAudioMixTiming.exportDuration(
				microphoneEndTime: microphoneEndTime,
				systemDuration: systemDuration
			).seconds,
			12,
			accuracy: 0.000_001
		)
	}

	func testWrittenSystemTimelineReportsTheLastSampleEnd() {
		var timeline = MacSystemAudioWrittenTimeline()
		timeline.recordSample(
			at: CMTime(seconds: 2, preferredTimescale: 48_000),
			duration: CMTime(seconds: 0.02, preferredTimescale: 48_000)
		)

		XCTAssertEqual(timeline.duration, 2.02, accuracy: 0.000_001)
	}

	func testActiveCombineCannotBeDismissed() {
		XCTAssertFalse(CombineRecordingsDismissalPolicy.allowsDismissal(isCombining: true))
		XCTAssertTrue(CombineRecordingsDismissalPolicy.allowsDismissal(isCombining: false))
	}

    func testCaptureHealthRequiresARealFirstWrite() {
        let health = RecordingCaptureHealth()
        let start = Date(timeIntervalSince1970: 1_000)
        health.resetSession(at: start)

        XCTAssertEqual(
            health.assessment(
                at: start.addingTimeInterval(2),
                firstBufferTimeout: 5,
                stallTimeout: 5
            ),
            .starting
        )
        XCTAssertEqual(
            health.assessment(
                at: start.addingTimeInterval(5),
                firstBufferTimeout: 5,
                stallTimeout: 5
            ),
            .noInitialAudio
        )
    }

    func testCaptureHealthDetectsAStalledInputAfterSuccessfulWrites() {
        let health = RecordingCaptureHealth()
        let start = Date(timeIntervalSince1970: 2_000)
        health.resetSession(at: start)

        XCTAssertTrue(health.recordSuccessfulWrite(frameCount: 4_096, at: start.addingTimeInterval(1)))
        XCTAssertFalse(health.recordSuccessfulWrite(frameCount: 4_096, at: start.addingTimeInterval(2)))
        XCTAssertEqual(
            health.assessment(
                at: start.addingTimeInterval(6),
                firstBufferTimeout: 5,
                stallTimeout: 5
            ),
            .healthy
        )
        XCTAssertEqual(
            health.assessment(
                at: start.addingTimeInterval(7),
                firstBufferTimeout: 5,
                stallTimeout: 5
            ),
            .stalled
        )
        XCTAssertEqual(health.snapshot().totalFramesWritten, 8_192)
    }

    func testCaptureHealthSurfacesAndThenClearsAWriteFailure() {
        let health = RecordingCaptureHealth()
        let start = Date(timeIntervalSince1970: 3_000)
        health.resetSession(at: start)

        XCTAssertTrue(health.recordWriteFailure("disk write failed", at: start.addingTimeInterval(1)))
        XCTAssertFalse(health.recordWriteFailure("disk write failed", at: start.addingTimeInterval(2)))
        XCTAssertEqual(
            health.assessment(
                at: start.addingTimeInterval(2),
                firstBufferTimeout: 5,
                stallTimeout: 5
            ),
            .writeFailed("disk write failed")
        )

        XCTAssertTrue(health.recordSuccessfulWrite(frameCount: 512, at: start.addingTimeInterval(3)))
        XCTAssertEqual(
            health.assessment(
                at: start.addingTimeInterval(3),
                firstBufferTimeout: 5,
                stallTimeout: 5
            ),
            .healthy
        )
    }

    func testFinalizationPlanSalvagesEitherIndependentTrack() {
        XCTAssertEqual(
            MacRecordingFinalizationPlan.choose(hasMicrophoneAudio: true, hasSystemAudio: true),
            .mixMicrophoneAndSystem
        )
        XCTAssertEqual(
            MacRecordingFinalizationPlan.choose(hasMicrophoneAudio: true, hasSystemAudio: false),
            .microphoneOnly
        )
        XCTAssertEqual(
            MacRecordingFinalizationPlan.choose(hasMicrophoneAudio: false, hasSystemAudio: true),
            .systemOnly
        )
        XCTAssertEqual(
            MacRecordingFinalizationPlan.choose(hasMicrophoneAudio: false, hasSystemAudio: false),
            .unavailable
        )
    }

    func testRecoveryStoreMovesScratchFilesOutOfTemporaryStorage() throws {
        let testRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacRecordingReliabilityTests-\(UUID().uuidString)", isDirectory: true)
        let scratchRoot = testRoot.appendingPathComponent("Scratch", isDirectory: true)
        let recoveryRoot = testRoot.appendingPathComponent("Recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: testRoot) }

        let microphoneURL = scratchRoot.appendingPathComponent("meeting.caf")
        let systemURL = scratchRoot.appendingPathComponent("meeting-system.m4a")
        try Data("microphone".utf8).write(to: microphoneURL)
        try Data("system".utf8).write(to: systemURL)

        let result = try RecordingRecoveryStore.preserve(
            files: [microphoneURL, systemURL],
            intendedFinalURL: URL(fileURLWithPath: "/Documents/meeting.m4a"),
            reason: "test failure",
            rootDirectory: recoveryRoot,
            now: Date(timeIntervalSince1970: 4_000)
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: microphoneURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: systemURL.path))
        XCTAssertEqual(result.preservedFileURLs.count, 2)
        XCTAssertTrue(result.preservedFileURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: result.directoryURL.appendingPathComponent("Recovery Info.txt").path
            )
        )

        let inventory = RecordingRecoveryStore.diagnosticInventory(
            rootDirectory: recoveryRoot,
            fileManager: .default
        )
        XCTAssertTrue(inventory.contains("Recording recovery sessions:"))
        XCTAssertTrue(inventory.contains(result.directoryURL.lastPathComponent))
        XCTAssertTrue(inventory.contains("3 files"))
    }

    // MARK: - Input tap format readiness

    /// The shipping failure, in the shape the diagnostic log recorded it: a C922
    /// webcam running at 16 kHz while the engine reports a 48 kHz node. The tap
    /// was installed anyway, AUHAL delivered nothing, and the segment recorded
    /// zero frames until the capture watchdog rebuilt it five seconds later —
    /// losing the first five seconds of every such recording.
    ///
    /// Measured against a real 16 kHz input, this state delivers zero frames
    /// whether the tap asks for the node format or the hardware format, and
    /// fails `start()` outright with `nil`. There is no format to fall back to,
    /// so the only correct answer is to reject the device.
    func testSampleRateMismatchIsRejected() {
        XCTAssertEqual(
            MacInputTapFormatPolicy.readiness(
                for: MacInputFormatSnapshot(
                    hardwareSampleRate: 16_000,
                    hardwareChannelCount: 2,
                    nodeSampleRate: 48_000,
                    nodeChannelCount: 2
                )
            ),
            .sampleRateMismatch
        )
    }

    /// The built-in MacBook microphone reports one hardware channel against the
    /// node's two, and captures perfectly — as does an iPhone Continuity
    /// microphone with the same shape. Rejecting a channel-count disagreement
    /// would refuse the most common input on a Mac, so the policy must ignore it
    /// and look only at the sample rate.
    func testChannelCountDisagreementIsStillUsable() {
        for snapshot in [
            // Built-in MacBook Pro microphone.
            MacInputFormatSnapshot(
                hardwareSampleRate: 48_000,
                hardwareChannelCount: 1,
                nodeSampleRate: 48_000,
                nodeChannelCount: 2
            ),
            // iPhone Continuity microphone.
            MacInputFormatSnapshot(
                hardwareSampleRate: 48_000,
                hardwareChannelCount: 1,
                nodeSampleRate: 48_000,
                nodeChannelCount: 2
            )
        ] {
            XCTAssertEqual(MacInputTapFormatPolicy.readiness(for: snapshot), .usable)
        }
    }

    /// A matching rate on a plain two-channel device — the common healthy case.
    func testMatchingSampleRateIsUsable() {
        XCTAssertEqual(
            MacInputTapFormatPolicy.readiness(
                for: MacInputFormatSnapshot(
                    hardwareSampleRate: 48_000,
                    hardwareChannelCount: 2,
                    nodeSampleRate: 48_000,
                    nodeChannelCount: 2
                )
            ),
            .usable
        )
    }

    /// An absent format means no input is enabled at all, which is a different
    /// failure from a device whose rate simply does not match.
    func testMissingFormatReportsUnavailable() {
        for snapshot in [
            MacInputFormatSnapshot(
                hardwareSampleRate: 0,
                hardwareChannelCount: 2,
                nodeSampleRate: 48_000,
                nodeChannelCount: 2
            ),
            MacInputFormatSnapshot(
                hardwareSampleRate: 48_000,
                hardwareChannelCount: 2,
                nodeSampleRate: 48_000,
                nodeChannelCount: 0
            )
        ] {
            XCTAssertEqual(MacInputTapFormatPolicy.readiness(for: snapshot), .unavailable)
        }
    }

    /// Sample rates arrive as doubles, so a rate that differs only by floating
    /// point noise must not reject a healthy device.
    func testFloatingPointNoiseIsStillUsable() {
        XCTAssertEqual(
            MacInputTapFormatPolicy.readiness(
                for: MacInputFormatSnapshot(
                    hardwareSampleRate: 44_100.000_001,
                    hardwareChannelCount: 1,
                    nodeSampleRate: 44_100,
                    nodeChannelCount: 1
                )
            ),
            .usable
        )
    }

    /// A rejected start must name both rates. Without them the log says only
    /// that the microphone failed, which is what made the original bug look like
    /// bad hardware for six weeks.
    func testMismatchDescriptionNamesBothRates() {
        let description = MacInputTapFormatPolicy.mismatchDescription(
            for: MacInputFormatSnapshot(
                hardwareSampleRate: 16_000,
                hardwareChannelCount: 2,
                nodeSampleRate: 48_000,
                nodeChannelCount: 2
            )
        )

        XCTAssertTrue(description.contains("16000.0"))
        XCTAssertTrue(description.contains("48000.0"))
    }
}

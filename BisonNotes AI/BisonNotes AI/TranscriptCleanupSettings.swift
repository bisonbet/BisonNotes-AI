//
//  TranscriptCleanupSettings.swift
//  BisonNotes AI
//
//  Fixed, device-local configuration for the optional English transcript
//  cleanup feature.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

enum TranscriptCleanupSettings {
    static let modelId = "mlx-community/S1-mini-MLX-8bit"
    static let modelRevision = "f0d7fe6b2f57e53f454f7da2110412f9820c490e"
    static let promptVersion = "s1-mini-normalizer-v1"
    static let modelAttribution = "S1-mini by Superwhisper"
    static let defaultEnabled = false

    static let systemPrompt =
        "You are a text normalizer for speech-to-text transcripts. The input begins with a control line specifying the styling, structure, and context settings; clean the transcript to match those settings and output only the cleaned text."
    static let controlLine = "[Styling: semi-formal] [Structure: prose] [Context: general]"

    enum Keys {
        static let enabled = "transcriptCleanupEnabled"
    }

    static func userMessage(for rawText: String) -> String {
        "\(controlLine)\n\(rawText)"
    }

    static func messages(for rawText: String) -> [[String: any Sendable]] {
        [
            ["role": "system", "content": systemPrompt],
            ["role": "user", "content": userMessage(for: rawText)]
        ]
    }

    /// Automatic cleanup runs only while the Transcript Cleanup beta is on and
    /// the user has turned cleanup on within it.
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        guard BetaFeatures.isEnabled(.transcriptCleanup, defaults: defaults) else {
            return false
        }
        return isOptedIn(in: defaults)
    }

    /// The cleanup toggle's own stored value, regardless of the beta gate.
    static func isOptedIn(in defaults: UserDefaults = .standard) -> Bool {
        guard let value = defaults.object(forKey: Keys.enabled) as? Bool else {
            return defaultEnabled
        }
        return value
    }

    static func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: Keys.enabled)
    }

    static var availability: TranscriptCleanupAvailability {
        #if os(watchOS)
        return .unsupported("Transcript cleanup is unavailable on Apple Watch.")
        #elseif targetEnvironment(simulator)
        return .unsupported("Transcript cleanup is unavailable in the simulator.")
        #elseif os(macOS)
        #if arch(arm64)
        return DeviceCapabilities.supportsMLX
            ? .available
            : .unsupported("This Mac does not have enough memory for on-device cleanup.")
        #else
        return .unsupported("Transcript cleanup requires Apple silicon on macOS.")
        #endif
        #else
        #if canImport(UIKit)
        if ProcessInfo.processInfo.isiOSAppOnMac {
            return .unsupported("Transcript cleanup is unavailable in the iOS app running on Mac.")
        }
        #endif
        return DeviceCapabilities.supportsMLX
            ? .available
            : .unsupported("This device does not have enough memory for on-device cleanup.")
        #endif
    }
}

enum TranscriptCleanupAvailability: Equatable, Sendable {
    case available
    case unsupported(String)

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    var explanation: String? {
        if case .unsupported(let explanation) = self { return explanation }
        return nil
    }
}

enum TranscriptCleanupMode: Sendable, Equatable {
    case automatic
    case manual(confirmedEnglish: Bool)
}

struct TranscriptCleanupConfiguration: Sendable, Equatable {
    let enabled: Bool
    let mode: TranscriptCleanupMode
    let languageCode: String?

    static func automatic(
        defaults: UserDefaults = .standard,
        languageCode: String? = nil
    ) -> TranscriptCleanupConfiguration {
        TranscriptCleanupConfiguration(
            enabled: TranscriptCleanupSettings.isEnabled(in: defaults),
            mode: .automatic,
            languageCode: languageCode
        )
    }

    static func manual(
        languageCode: String? = nil,
        confirmedEnglish: Bool = false
    ) -> TranscriptCleanupConfiguration {
        TranscriptCleanupConfiguration(
            enabled: true,
            mode: .manual(confirmedEnglish: confirmedEnglish),
            languageCode: languageCode
        )
    }
}

enum TranscriptCleanupWarning: Equatable, Sendable, LocalizedError {
    case missingModel
    case unsupportedPlatform(String)
    case nonEnglish
    case uncertainLanguage
    case resourceFailure
    case invalidOutput
    case staleResult
    case cancelled
    /// Some passages could not be cleaned and kept their original text; the
    /// rest of the cleaned result was saved. Carries the passage count.
    case partiallyCleaned(Int)
    /// Cleanup was paused because the app left the foreground. Finished
    /// passages are kept and the run resumes from them.
    case paused
    /// The run reached `TranscriptCleanupCoordinator.maximumRunDuration` and
    /// stopped so other on-device model work could run. Finished passages are
    /// kept and the next run resumes from them.
    case timeLimitReached
    /// Cleanup stopped, or did not start, because a transcription job is
    /// running; S1-mini and that job's models are not run together. Finished
    /// passages are kept.
    case waitingForTranscription
    /// Cleanup stopped, or did not start, because a recording is in progress;
    /// S1-mini and the recorder's audio engine and live models are not run
    /// together. Finished passages are kept.
    case waitingForRecording

    var errorDescription: String? { userVisibleMessage }

    /// True when the cleanup result is still saved and shown alongside this
    /// warning. Every other warning means the original transcript was kept.
    var keepsCleanedResult: Bool {
        if case .partiallyCleaned = self { return true }
        return false
    }

    var userVisibleMessage: String {
        switch self {
        case .missingModel:
            return "Transcript saved. Download S1-mini to clean up English text."
        case .unsupportedPlatform(let reason):
            return reason
        case .nonEnglish:
            return "Transcript cleanup is available for English text only. The original transcript was kept."
        case .uncertainLanguage:
            return "The language could not be confirmed as English, so the original transcript was kept."
        case .resourceFailure:
            // Deliberately does not name the model as the cause. This case also
            // covers the per-generation timeout, the whole-run deadline, and a
            // request that could not be chunked under the input budget — none of
            // which mean the model is missing. Genuine unavailability has its own
            // case, `.missingModel`, which tells the user to download S1-mini.
            return "Transcript cleanup could not finish on this device. The original transcript was kept."
        case .invalidOutput:
            return "Transcript cleanup returned an invalid result. The original transcript was kept."
        case .staleResult:
            return "Transcript cleanup finished after the transcript changed. Its result was discarded."
        case .cancelled:
            return "Transcript cleanup was cancelled. The original transcript was kept."
        case .partiallyCleaned(let count):
            let passages = count == 1 ? "1 passage" : "\(count) passages"
            return "Transcript cleaned. \(passages) could not be cleaned and show the original text."
        case .paused:
            return "Transcript cleanup paused when the app left the foreground. "
                + "Finished passages are kept; clean up again to continue from where it stopped."
        case .timeLimitReached:
            return "Transcript cleanup paused after 10 minutes so other on-device work could run. "
                + "Finished passages are kept; clean up again to continue from where it stopped."
        case .waitingForTranscription:
            return "Transcript cleanup waits while a transcription is running. "
                + "Finished passages are kept; clean up again when the transcription finishes."
        case .waitingForRecording:
            return "Transcript cleanup waits while a recording is in progress. "
                + "Finished passages are kept; clean up again when the recording stops."
        }
    }

    var logCategory: String {
        switch self {
        case .missingModel: return "missing-model"
        case .unsupportedPlatform: return "unsupported-platform"
        case .nonEnglish: return "non-english"
        case .uncertainLanguage: return "uncertain-language"
        case .resourceFailure: return "resource-failure"
        case .invalidOutput: return "invalid-output"
        case .staleResult: return "stale-result"
        case .cancelled: return "cancelled"
        case .partiallyCleaned: return "partially-cleaned"
        case .paused: return "paused"
        case .timeLimitReached: return "time-limit"
        case .waitingForTranscription: return "waiting-for-transcription"
        case .waitingForRecording: return "waiting-for-recording"
        }
    }
}

enum TranscriptCleanupFinishReason: Sendable, Equatable {
    case stop
    case length
    case cancelled
}

struct TranscriptCleanupGeneration: Sendable, Equatable {
    let text: String
    let inputTokenCount: Int
    let outputTokenCount: Int
    let finishReason: TranscriptCleanupFinishReason
}

enum TranscriptCleanupNormalizerError: Error, Equatable, Sendable {
    case modelUnavailable
    case templateUnavailable
    case generationFailed
    case invalidRequest
    case invalidOutput
    case cancelled
    /// The output ran to the token cap even after the split retry. At
    /// temperature 0 the same passage does so every time.
    case outputTruncated
}

/// Progress through one cleanup run, in passages (model-sized pieces of the
/// transcript). The total is known once the run has planned its pieces.
struct TranscriptCleanupProgress: Sendable, Equatable {
    let completedPieces: Int
    let totalPieces: Int

    var fractionCompleted: Double {
        totalPieces > 0 ? Double(completedPieces) / Double(totalPieces) : 0
    }
}

/// What one piece of a cleanup run produced. `keptOriginal` records a piece
/// the model could not clean, so a resumed run does not retry a deterministic
/// (temperature 0) failure.
enum TranscriptCleanupPieceOutcome: Codable, Equatable, Sendable {
    case cleaned(String)
    case keptOriginal
}

/// Durable record of finished pieces, so an interrupted run — paused in the
/// background, cancelled, or killed — resumes rather than starting over.
protocol TranscriptCleanupCheckpointing: Sendable {
    func outcome(forPiece key: String) async -> TranscriptCleanupPieceOutcome?
    func record(_ outcome: TranscriptCleanupPieceOutcome, forPiece key: String) async
    /// Writes anything recorded but not yet durable. Called when a run ends,
    /// however it ends, so batching writes never loses a paused run's work.
    func flush() async
}

/// The cheap checks that decide, before any model is loaded, whether a
/// cleanup run should be queued at all.
enum TranscriptCleanupPreflight: Sendable, Equatable {
    /// Cleanup is off or there is nothing to clean.
    case notNeeded
    /// Cleanup cannot run; the warning says why. The original transcript stands.
    case blocked(TranscriptCleanupWarning)
    case ready

    /// The warning to report with the raw transcript, if cleanup is blocked.
    var warning: TranscriptCleanupWarning? {
        if case .blocked(let warning) = self { return warning }
        return nil
    }
}

/// What a save path hands the queue for a fresh transcript: the preflight
/// verdict and the language it was checked for. Carried together, so the
/// queue is never asked to clean for a language preflight did not check.
struct TranscriptCleanupRequest: Sendable, Equatable {
    let preflight: TranscriptCleanupPreflight
    let languageCode: String?

    var warning: TranscriptCleanupWarning? { preflight.warning }
}

/// Normalization is injected so all chunking, validation, stale-result, and
/// preservation behavior can be tested without downloading a model.
protocol TranscriptCleanupNormalizing: Sendable {
    var isReady: Bool { get async }
    func renderedRequestTokenCount(for rawText: String) async throws -> Int
    func normalize(_ rawText: String) async throws -> TranscriptCleanupGeneration
    func releaseResources() async
}

struct TranscriptCleanupResult: Sendable {
    let segments: [TranscriptSegment]
    let warning: TranscriptCleanupWarning?
    let cleanedSegmentCount: Int
    /// Passages that kept their original text for a reason that may pass — a
    /// timeout, a GPU or generation error. They are not checkpointed, so a
    /// retry runs them again; a deterministic failure is not counted here.
    var retryablePieceCount = 0

    var didClean: Bool { warning == nil && cleanedSegmentCount > 0 }
}

/// A process-local permit shared by cleanup and the existing MLX summary
/// engine. Model containers are still owned by their respective actors, but
/// generation ownership is explicit across those actors.
actor MLXModelResourceCoordinator {
    static let shared = MLXModelResourceCoordinator()

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var isOccupied = false
    private var waiters: [Waiter] = []

    /// Returns false when the caller was cancelled while waiting. A plain
    /// continuation would leave a cancelled cleanup request queued behind a
    /// long summary generation, making the editor's Cancel action appear stuck.
    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if !isOccupied {
            isOccupied = true
            return true
        }

        let id = UUID()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        }, onCancel: {
            Task { await self.cancelWaiter(id: id) }
        })
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.continuation.resume(returning: true)
        } else {
            isOccupied = false
        }
    }

    func withExclusive<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        guard await acquire() else { throw CancellationError() }
        defer { release() }
        try Task.checkCancellation()
        #if os(iOS)
        let access = MLXSummaryJob.current?.access ?? MLXGPUAccess()
        return try await access.protect(operation)
        #else
        return try await operation()
        #endif
    }
}

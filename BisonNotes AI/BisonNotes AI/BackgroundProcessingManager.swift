//
//  BackgroundProcessingManager.swift
//  Audio Journal
//
//  Background processing manager for handling transcription and summarization jobs
//

import Foundation
import SwiftUI
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif
import CoreData
import AVFoundation
import AVKit
#if canImport(BackgroundTasks)
import BackgroundTasks
#endif

// MARK: - Processing Job Models

struct ProcessingJob: Identifiable, Codable {
    let id: UUID
    let type: JobType
    let recordingPath: String // Changed from URL to String for relative path
    let recordingName: String
    let modelName: String?
    /// Optional alternative audio file to transcribe from (e.g. cleaned audio).
    /// When set, transcription reads from this file instead of `recordingPath`,
    /// but the recording identity and Core Data associations use `recordingPath`.
    /// The file is automatically deleted when the job completes or fails.
    let sourceAudioPath: String?
    let status: JobProcessingStatus
    let progress: Double
    let startTime: Date
    /// When the job actually began processing (transitioned from queued to processing).
    /// Not persisted — only valid for the current app session.
    let processingStartTime: Date?
    let completionTime: Date?
    let chunks: [AudioChunk]?
    let error: String?
    /// Completed-file local speaker-label choices captured when a Parakeet
    /// transcription is enqueued. Persisting the snapshot prevents a resumed
    /// job from changing behavior after a settings edit or app relaunch.
    let localSpeakerLabelsConfiguration: LocalSpeakerLabelsConfiguration
    /// Automatic cleanup is captured when the logical transcription job is
    /// queued, so a delayed or resumed job cannot change behavior after a
    /// settings edit.
    let transcriptCleanupEnabled: Bool
    /// The Summary Prompt template a summarization job was queued with (for
    /// example, a regenerated summary's own). Nil uses the default for new
    /// summaries when the job runs.
    let summaryPromptTemplate: SummaryPromptTemplate?

    // Exclude processingStartTime from Codable to avoid forward-compatibility issues
    private enum CodingKeys: String, CodingKey {
        case id, type, recordingPath, recordingName, modelName, sourceAudioPath, status, progress,
             startTime, completionTime, chunks, error, localSpeakerLabelsConfiguration,
             transcriptCleanupEnabled, summaryPromptTemplate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        type = try container.decode(JobType.self, forKey: .type)
        recordingPath = try container.decode(String.self, forKey: .recordingPath)
        recordingName = try container.decode(String.self, forKey: .recordingName)
        modelName = try container.decodeIfPresent(String.self, forKey: .modelName)
        sourceAudioPath = try container.decodeIfPresent(String.self, forKey: .sourceAudioPath)
        status = try container.decode(JobProcessingStatus.self, forKey: .status)
        progress = try container.decode(Double.self, forKey: .progress)
        startTime = try container.decode(Date.self, forKey: .startTime)
        processingStartTime = nil
        completionTime = try container.decodeIfPresent(Date.self, forKey: .completionTime)
        chunks = try container.decodeIfPresent([AudioChunk].self, forKey: .chunks)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        let decodedConfiguration = try? container.decode(
            LocalSpeakerLabelsConfiguration.self,
            forKey: .localSpeakerLabelsConfiguration
        )
        if case .transcription(engine: .fluidAudio) = type {
            localSpeakerLabelsConfiguration = decodedConfiguration ?? LocalSpeakerLabelsConfiguration()
        } else {
            localSpeakerLabelsConfiguration = LocalSpeakerLabelsConfiguration()
        }
        transcriptCleanupEnabled = try container.decodeIfPresent(Bool.self, forKey: .transcriptCleanupEnabled) ?? false
        summaryPromptTemplate = try container.decodeIfPresent(
            SummaryPromptTemplate.self,
            forKey: .summaryPromptTemplate
        )
    }

    // Computed property to get absolute URL when needed
    var recordingURL: URL {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            // Fallback to a temporary URL if documents directory is not available
            return URL(fileURLWithPath: "/tmp/\(recordingPath)")
        }
        return documentsURL.appendingPathComponent(recordingPath)
    }

    /// The URL to actually read audio from. Uses `sourceAudioPath` (cleaned audio) if set,
    /// otherwise falls back to `recordingURL`.
    var audioSourceURL: URL {
        guard let sourcePath = sourceAudioPath else { return recordingURL }
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return URL(fileURLWithPath: "/tmp/\(sourcePath)")
        }
        return documentsURL.appendingPathComponent(sourcePath)
    }

    init(
        type: JobType,
        recordingURL: URL,
        recordingName: String,
        modelName: String? = nil,
        sourceAudioURL: URL? = nil,
        chunks: [AudioChunk]? = nil,
        localSpeakerLabelsConfiguration: LocalSpeakerLabelsConfiguration = LocalSpeakerLabelsConfiguration(),
        transcriptCleanupEnabled: Bool = false,
        summaryPromptTemplate: SummaryPromptTemplate? = nil
    ) {
        self.id = UUID()
        self.type = type
        // Store only the filename as relative path
        self.recordingPath = recordingURL.lastPathComponent
        self.recordingName = recordingName
        self.modelName = modelName
        self.sourceAudioPath = sourceAudioURL?.lastPathComponent
        self.status = .queued
        self.progress = 0.0
        self.startTime = Date()
        self.processingStartTime = nil
        self.completionTime = nil
        self.chunks = chunks
        self.error = nil
        if case .transcription(engine: .fluidAudio) = type {
            self.localSpeakerLabelsConfiguration = localSpeakerLabelsConfiguration
        } else {
            self.localSpeakerLabelsConfiguration = LocalSpeakerLabelsConfiguration()
        }
        self.transcriptCleanupEnabled = transcriptCleanupEnabled
        self.summaryPromptTemplate = summaryPromptTemplate
    }

    /// System diagnostics can print the activity name verbatim.
    var activityName: String { "AudioProcessing-\(id.uuidString)" }

    func withStatus(_ status: JobProcessingStatus) -> ProcessingJob {
        ProcessingJob(
            id: self.id,
            type: self.type,
            recordingPath: self.recordingPath,
            recordingName: self.recordingName,
            modelName: self.modelName,
            sourceAudioPath: self.sourceAudioPath,
            status: status,
            progress: self.progress,
            startTime: self.startTime,
            processingStartTime: status == .processing ? Date() : nil,
            completionTime: status.isTerminal ? Date() : nil,
            chunks: self.chunks,
            error: status.errorMessage,
            localSpeakerLabelsConfiguration: self.localSpeakerLabelsConfiguration,
            transcriptCleanupEnabled: self.transcriptCleanupEnabled,
            summaryPromptTemplate: self.summaryPromptTemplate
        )
    }

    func withProgress(_ progress: Double) -> ProcessingJob {
        ProcessingJob(
            id: self.id,
            type: self.type,
            recordingPath: self.recordingPath,
            recordingName: self.recordingName,
            modelName: self.modelName,
            sourceAudioPath: self.sourceAudioPath,
            status: self.status,
            progress: progress,
            startTime: self.startTime,
            processingStartTime: self.processingStartTime,
            completionTime: self.completionTime,
            chunks: self.chunks,
            error: self.error,
            localSpeakerLabelsConfiguration: self.localSpeakerLabelsConfiguration,
            transcriptCleanupEnabled: self.transcriptCleanupEnabled,
            summaryPromptTemplate: self.summaryPromptTemplate
        )
    }

    init(
        id: UUID,
        type: JobType,
        recordingPath: String,
        recordingName: String,
        modelName: String? = nil,
        sourceAudioPath: String? = nil,
        status: JobProcessingStatus,
        progress: Double,
        startTime: Date,
        processingStartTime: Date? = nil,
        completionTime: Date?,
        chunks: [AudioChunk]?,
        error: String?,
        localSpeakerLabelsConfiguration: LocalSpeakerLabelsConfiguration = LocalSpeakerLabelsConfiguration(),
        transcriptCleanupEnabled: Bool = false,
        summaryPromptTemplate: SummaryPromptTemplate? = nil
    ) {
        self.id = id
        self.type = type
        self.recordingPath = recordingPath
        self.recordingName = recordingName
        self.modelName = modelName
        self.sourceAudioPath = sourceAudioPath
        self.status = status
        self.progress = progress
        self.startTime = startTime
        self.processingStartTime = processingStartTime
        self.completionTime = completionTime
        self.chunks = chunks
        self.error = error
        if case .transcription(engine: .fluidAudio) = type {
            self.localSpeakerLabelsConfiguration = localSpeakerLabelsConfiguration
        } else {
            self.localSpeakerLabelsConfiguration = LocalSpeakerLabelsConfiguration()
        }
        self.transcriptCleanupEnabled = transcriptCleanupEnabled
        self.summaryPromptTemplate = summaryPromptTemplate
    }
}

private struct ProcessingJobPersistenceEnvelope: Codable {
    let version: Int
    let modelName: String?
    let localSpeakerLabelsConfiguration: LocalSpeakerLabelsConfiguration
    let transcriptCleanupEnabled: Bool?
    let summaryPromptTemplate: SummaryPromptTemplate?
}

extension ProcessingJob {
    static let persistenceEnvelopePrefix = "bisonnotes-processing-job-v1:"

    /// ProcessingJobEntry has no extensible metadata column. Store the
    /// resumable local-label and transcript-cleanup snapshots in its existing
    /// optional model-name field while preserving the caller's actual model
    /// name inside a tagged envelope. This avoids a Core Data migration.
    var persistedModelNameValue: String? {
        switch type {
        case .transcription:
            break
        case .summarization:
            // A summary job without a chosen template keeps its plain model
            // name, exactly as before templates existed.
            guard summaryPromptTemplate != nil else { return modelName }
        }
        let envelope = ProcessingJobPersistenceEnvelope(
            version: 1,
            modelName: modelName,
            localSpeakerLabelsConfiguration: localSpeakerLabelsConfiguration,
            transcriptCleanupEnabled: transcriptCleanupEnabled,
            summaryPromptTemplate: summaryPromptTemplate
        )
        guard let data = try? JSONEncoder().encode(envelope) else {
            return modelName
        }
        return Self.persistenceEnvelopePrefix + data.base64EncodedString()
    }

    static func restoredPersistenceValues(
        from persistedModelName: String?
    ) -> (
        modelName: String?,
        configuration: LocalSpeakerLabelsConfiguration,
        transcriptCleanupEnabled: Bool,
        summaryPromptTemplate: SummaryPromptTemplate?
    ) {
        guard let persistedModelName,
              persistedModelName.hasPrefix(persistenceEnvelopePrefix) else {
            return (persistedModelName, LocalSpeakerLabelsConfiguration(), false, nil)
        }
        let encoded = String(persistedModelName.dropFirst(persistenceEnvelopePrefix.count))
        guard let data = Data(base64Encoded: encoded),
              let envelope = try? JSONDecoder().decode(ProcessingJobPersistenceEnvelope.self, from: data),
              envelope.version == 1 else {
            return (nil, LocalSpeakerLabelsConfiguration(), false, nil)
        }
        return (
            envelope.modelName,
            envelope.localSpeakerLabelsConfiguration,
            envelope.transcriptCleanupEnabled ?? false,
            envelope.summaryPromptTemplate
        )
    }
}

enum JobType: Codable {
    case transcription(engine: TranscriptionEngine)
    case summarization(engine: String)

    var displayName: String {
        switch self {
        case .transcription(let engine):
            return "Transcription (\(engine.rawValue))"
        case .summarization(let engine):
            return "Summarization (\(engine))"
        }
    }

    var isTranscription: Bool {
        if case .transcription = self { return true }
        return false
    }

    var isSummarization: Bool {
        if case .summarization = self { return true }
        return false
    }

    var engineName: String {
        switch self {
        case .transcription(let engine):
            return engine.rawValue
        case .summarization(let engine):
            return engine
        }
    }

    // MARK: - Codable Implementation

    private enum CodingKeys: String, CodingKey {
        case type
        case engine
    }

    private enum JobTypeIdentifier: String, Codable {
        case transcription
        case summarization
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(JobTypeIdentifier.self, forKey: .type)

        switch type {
        case .transcription:
            let engineRawValue = try container.decode(String.self, forKey: .engine)
            // Do not run a restored job through an arbitrary replacement. In
            // particular, FluidAudio may be unsupported or its model may not be
            // downloaded yet. Keep the job waiting until the user retries it with
            // a configured engine rather than resuming it only to fail.
            let engine = TranscriptionEngine(rawValue: engineRawValue) ?? .notConfigured
            self = .transcription(engine: engine)
        case .summarization:
            let engine = try container.decode(String.self, forKey: .engine)
            self = .summarization(engine: Self.migratedSummarizationEngineName(engine))
        }
    }

    private static func migratedSummarizationEngineName(_ engineName: String) -> String {
        let normalized = engineName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let validEngineNames = Set(AIEngineType.allCases.map(\.rawValue))
        guard normalized == "openai" || normalized == "gpt-4" || normalized == "gpt-3.5" || !validEngineNames.contains(engineName) else {
            return engineName
        }

        return DeviceCapabilities.supportsMLX
            ? AIEngineType.mlxSwift.rawValue
            : AIEngineType.mistralAI.rawValue
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case .transcription(let engine):
            try container.encode(JobTypeIdentifier.transcription, forKey: .type)
            try container.encode(engine.rawValue, forKey: .engine)
        case .summarization(let engine):
            try container.encode(JobTypeIdentifier.summarization, forKey: .type)
            try container.encode(engine, forKey: .engine)
        }
    }
}

enum BackgroundSummarizationRoute: Equatable {
    case ollama
    case selectedEngine

    init(engineName: String) {
        switch engineName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ollama", "local", "local llm (ollama)":
            self = .ollama
        default:
            self = .selectedEngine
        }
    }
}

enum JobProcessingStatus: Codable, Equatable {
    case ready
    case queued
    case processing
    case completed
    case failed(String)
    case cancelled
    case interrupted(String)

    var isError: Bool {
        if case .failed = self {
            return true
        }
        return false
    }

    var isCancelled: Bool {
        if case .cancelled = self {
            return true
        }
        return false
    }

    var isInterrupted: Bool {
        if case .interrupted = self {
            return true
        }
        return false
    }

    var isResumable: Bool {
        if case .interrupted = self {
            return true
        }
        return false
    }

    var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            return true
        default:
            return false
        }
    }

    var errorMessage: String? {
        switch self {
        case .failed(let message):
            return message
        case .interrupted(let reason):
            return reason
        default:
            return nil
        }
    }

    var displayName: String {
        switch self {
        case .ready:
            return "Ready"
        case .queued:
            return "Queued"
        case .processing:
            return "Processing"
        case .completed:
            return "Completed"
        case .failed:
            return "Failed"
        case .cancelled:
            return "Cancelled"
        case .interrupted:
            return "Interrupted"
        }
    }
}

/// The result of decoding a status stored by an older or newer app version.
/// `unsupported` is deliberately not a fallback status: callers must keep the
/// row out of the runnable queue and surface a recovery issue.
enum JobStatusDecodeResult: Equatable {
    case supported(JobProcessingStatus)
    case unsupported(rawValue: String?)
}

enum PersistedJobStatusDecoder {
    /// The Core Data writer uses title-case spellings for durable states. The
    /// lowercase `queued` spelling is the one verified legacy value written by
    /// older builds and remains read-only compatibility input. `.ready` is a
    /// manager-only initial state: the source/history audit found no
    /// production Core Data writer for `Ready`, so that raw value is unsafe to
    /// accept as a persisted job state.
    static func decode(_ rawValue: String?) -> JobStatusDecodeResult {
        switch rawValue {
        case "Queued", "queued":
            return .supported(.queued)
        case "Processing":
            return .supported(.processing)
        case "Completed":
            return .supported(.completed)
        case "Failed":
            return .supported(.failed(""))
        case "Cancelled":
            return .supported(.cancelled)
        case "Interrupted":
            return .supported(.interrupted(""))
        default:
            return .unsupported(rawValue: rawValue)
        }
    }
}

/// A persisted job that needs user-visible recovery rather than automatic
/// execution. The issue is intentionally separate from `activeJobs`, so an
/// unknown row cannot look runnable merely because it was decoded.
struct JobRecoveryIssue: Identifiable, Equatable {
    let id: UUID
    let jobID: UUID?
    let recordingName: String?
    let rawStatus: String?
    let message: String
    let isDurablyQuarantined: Bool

    init(
        jobID: UUID?,
        recordingName: String?,
        rawStatus: String?,
        message: String,
        isDurablyQuarantined: Bool,
        id: UUID? = nil
    ) {
        self.id = id ?? jobID ?? UUID()
        self.jobID = jobID
        self.recordingName = recordingName
        self.rawStatus = rawStatus
        self.message = message
        self.isDurablyQuarantined = isDurablyQuarantined
    }
}

/// Versioned, bounded diagnostic data stored in the existing job `error` field
/// when an unknown status is quarantined. It is not a new receipt or schema
/// value; older readers see the accompanying canonical `Failed` status.
enum JobRecoveryMarker {
    static let prefix = "bisonnotes-recovery-v1:"
    private static let missingRawStatus = "<missing>"
    private static let maximumFieldLength = 160

    private struct Payload: Codable {
        let version: Int
        let reason: String
        let rawStatus: String
    }

    static func encode(reason: String, rawStatus: String?) throws -> String {
        let payload = Payload(
            version: 1,
            reason: bounded(reason) ?? "Recovery required",
            rawStatus: bounded(rawStatus) ?? missingRawStatus
        )
        let data = try JSONEncoder().encode(payload)
        return prefix + data.base64EncodedString()
    }

    static func decode(_ value: String?) -> (reason: String, rawStatus: String?)? {
        guard let value, value.hasPrefix(prefix) else { return nil }
        let encodedPayload = String(value.dropFirst(prefix.count))
        guard let data = Data(base64Encoded: encodedPayload) else { return nil }
        do {
            let payload = try JSONDecoder().decode(Payload.self, from: data)
            guard payload.version == 1,
                  let reason = bounded(payload.reason),
                  !reason.isEmpty else { return nil }
            let rawStatus = payload.rawStatus == missingRawStatus
                ? nil
                : bounded(payload.rawStatus)
            return (reason, rawStatus)
        } catch {
            return nil
        }
    }

    private static func bounded(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "" }
        return String(normalized.prefix(maximumFieldLength))
    }
}

enum JobRecoveryIssueMessage {
    static func unsupportedStatus(_ rawStatus: String?) -> String {
        let boundedStatus = rawStatus.map { value in
            value
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let statusDescription = boundedStatus.map { "‘\(String($0.prefix(160)))’" } ?? "missing"
        return "This processing job has an unsupported persisted status \(statusDescription). "
            + "It was not started automatically and needs review."
    }

    static func invalidJob(_ reason: String) -> String {
        "This processing job could not be restored safely: \(reason). "
            + "It was not started automatically and needs review."
    }
}

enum BackgroundProcessingCrashRecoveryPolicy {
    static let failureMessage = "Not restarted because the previous app session crashed."

    static func statusAfterLaunch(
        status: JobProcessingStatus,
        previousSessionCrashed: Bool
    ) -> JobProcessingStatus {
        guard previousSessionCrashed, !status.isTerminal else { return status }
        return .failed(failureMessage)
    }
}

// MARK: - Background Processing Manager

@MainActor
class BackgroundProcessingManager: ObservableObject {

    // Mac doesn't expose battery state — UIDevice.batteryLevel returns -1
    // and accessing .batteryState spams "Error retrieving battery status" to the log.
    // Applies to "Designed for iPad" on Apple Silicon.
    fileprivate static var batteryLevelString: String {
        if PlatformDevice.isRunningOnMac {
            return "n/a (Mac)"
        }
        #if canImport(UIKit)
        return "\(UIDevice.current.batteryLevel)"
        #else
        return "n/a"
        #endif
    }

    fileprivate static var batteryStateString: String {
        if PlatformDevice.isRunningOnMac {
            return "n/a (Mac)"
        }
        #if canImport(UIKit)
        return "\(UIDevice.current.batteryState.rawValue)"
        #else
        return "n/a"
        #endif
    }

    // MARK: - Published Properties

    @Published var activeJobs: [ProcessingJob] = []
    @Published var processingStatus: JobProcessingStatus = .ready
    @Published var currentJob: ProcessingJob?
    let mlxProgress = MLXProgressStore()
    private var continuedSummary: MLXContinuedProcessing?
    @Published private(set) var coolingJobs = Set<UUID>()
    private var coolingTask: Task<Void, Never>?
    private var coolingInterval = MLXCoolingInterval()
    @Published private(set) var jobLoadError: String? = nil
    @Published private(set) var recoveryIssues: [JobRecoveryIssue] = []

    // MARK: - Completion Handlers

    var onTranscriptionCompleted: ((TranscriptData, ProcessingJob, LocalSpeakerLabelWarning?, TranscriptCleanupWarning?) -> Void)?

    // MARK: - Private Properties

    private var currentTaskHandle: Task<Void, Never>?
    private let transcriptCleanupQueue: TranscriptCleanupQueue
    #if DEBUG
    private var transcriptionProcessorForTesting: (
        @MainActor (ProcessingJob, TranscriptionEngine) async throws -> Void
    )?
    #endif
    private var externalTaskHandles: [UUID: Task<Void, Never>] = [:]
    /// Reason for the current cancellation — nil means user-initiated cancel
    private var cancellationReason: String?
    /// Cancellation can arrive while the processing reservation is being saved.
    private var cancelledPreparationJobIDs: Set<UUID> = []
    /// Maps job ID → old summary ID for regeneration jobs (delete old summary before saving new)
    private var regenerationSummaryIds: [UUID: UUID] = [:]
    private var backgroundTaskID: PlatformBackgroundTask.ID = .invalid
    private var backgroundTaskStartTime: Date?
    private var backgroundTimeMonitor: Task<Void, Never>?
    private var staleJobMonitor: Task<Void, Never>?
    private var isCleaningUpStaleJobs = false
    private let chunkingService = AudioFileChunkingService()
    private let localSpeakerLabelingCoordinator = LocalSpeakerLabelingCoordinator()
    private let transcriptCleanupCoordinator = TranscriptCleanupCoordinator.shared
    private let performanceOptimizer = PerformanceOptimizer.shared
    private let enhancedFileManager = EnhancedFileManager.shared
    private let audioSessionManager: EnhancedAudioSessionManager
    private let coreDataManager: CoreDataManager
    private var keepAlivePlayer: AVAudioPlayer?
    private var backgroundAudioKeepAliveActive = false
    private let previousSessionCrashed: Bool
    /// Jobs that were in flight when the previous session died. No automatic path
    /// may resume them for the rest of this session; the user can still retry one.
    private var crashProtectedJobIDs = Set<UUID>()

    // MARK: - Singleton

    private static var currentInstance: BackgroundProcessingManager?

    static let shared: BackgroundProcessingManager = {
        let instance = BackgroundProcessingManager()
        currentInstance = instance
        return instance
    }()

    /// Returns the manager only when another feature has already initialized it.
    ///
    /// Diagnostics must not access `shared` merely to inspect activity: its
    /// initialization loads jobs and may resume queued work.
    static var existingInstance: BackgroundProcessingManager? {
        currentInstance
    }

    private static let fluidAudioMinimumTranscribableDuration: TimeInterval = 0.3

    private init(
        audioSessionManager: EnhancedAudioSessionManager = .shared,
        coreDataManager: CoreDataManager = CoreDataManager(),
        transcriptCleanupQueue: TranscriptCleanupQueue = .shared,
        startBackgroundWork: Bool = true
    ) {
        self.audioSessionManager = audioSessionManager
        self.coreDataManager = coreDataManager
        self.transcriptCleanupQueue = transcriptCleanupQueue
        self.previousSessionCrashed = AppLog.shared.previousSessionCrashed

        guard coreDataManager.persistenceState.isOperational else {
            jobLoadError = "Background processing is unavailable because local storage is unavailable."
            AppLog.shared.coreData(
                "Background processing manager startup withheld because local storage is unavailable",
                level: .fault
            )
            return
        }

        do {
            try loadJobsFromCoreData()
        } catch {
            jobLoadError = error.localizedDescription
            AppLog.shared.coreData(
                "Background processing manager startup withheld because processing jobs could not be read: "
                    + error.localizedDescription,
                level: .error
            )
            return
        }
        guard startBackgroundWork else { return }
        Task {
            await cleanupStaleJobs()
        }
        if previousSessionCrashed {
            // Captured before the sweep below rewrites their statuses, so the
            // resume paths can still tell a pre-crash job from a fresh one.
            crashProtectedJobIDs = Set(activeJobs.map(\.id))
            failUnfinishedJobsAfterCrash()
        }
        setupAppLifecycleObservers()
        setupPerformanceOptimization()
        startStaleJobMonitoring()

        // Resume interrupted jobs and start processing queued jobs on initialization
        Task {
            if previousSessionCrashed {
                AppLog.shared.backgroundProcessing(
                    "Crash reconciliation completed; pre-crash jobs will not resume automatically",
                    level: .info
                )
            } else {
                await resumeInterruptedJobs()
                restoreCoolingJobs()
            }
            if !activeJobs.filter({ $0.status == .queued }).isEmpty {
                await processNextJob()
            }
        }
    }

    #if DEBUG
    static func makeForTesting(
        coreDataManager: CoreDataManager,
        audioSessionManager: EnhancedAudioSessionManager = .shared,
        startBackgroundWork: Bool = true,
        transcriptCleanupQueue: TranscriptCleanupQueue = .shared,
        transcriptionProcessor: (@MainActor (ProcessingJob, TranscriptionEngine) async throws -> Void)? = nil
    ) -> BackgroundProcessingManager {
        let manager = BackgroundProcessingManager(
            audioSessionManager: audioSessionManager,
            coreDataManager: coreDataManager,
            transcriptCleanupQueue: transcriptCleanupQueue,
            startBackgroundWork: startBackgroundWork
        )
        manager.transcriptionProcessorForTesting = transcriptionProcessor
        return manager
    }
    func resumePersistedJobsForTesting() async {
        await resumeInterruptedJobs(notify: false)
        restoreCoolingJobs()
        await processNextJob()
    }
    #endif

    private func requireLoadedJobStore() throws {
        guard coreDataManager.persistenceState.isOperational, jobLoadError == nil else {
            throw BackgroundProcessingError.persistenceUnavailable(
                jobLoadError ?? "Background processing is unavailable because local storage is unavailable."
            )
        }
    }

    private var canUseLoadedJobStore: Bool {
        coreDataManager.persistenceState.isOperational && jobLoadError == nil
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Performance Optimization Setup

    /// Starts a periodic monitor that reconciles stale/orphaned processing jobs every 60s.
    /// The initial 60s sleep is intentional — `init` already handles the first pass via `resumeInterruptedJobs()`.
    private func startStaleJobMonitoring() {
        staleJobMonitor?.cancel()
        staleJobMonitor = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000) // 60 seconds
                if !Task.isCancelled {
                    await cleanupStaleJobs()
                }
            }
        }
    }

    private func setupPerformanceOptimization() {
        // Start periodic optimization
        Task {
            await performanceOptimizer.optimizeBackgroundProcessing()
            await performanceOptimizer.optimizeNetworkUsage()
        }

        // Start background time monitoring
        startBackgroundTimeMonitoring()
    }

    private func startBackgroundTimeMonitoring() {
        // Cancel any existing monitoring
        backgroundTimeMonitor?.cancel()

        // Start periodic monitoring every 10 seconds to catch tasks that need refreshing
        // We refresh at 25s, so checking every 10s ensures we catch them before the 30s iOS warning
        backgroundTimeMonitor = Task {
            while !Task.isCancelled && backgroundTaskID != .invalid {
                try? await Task.sleep(nanoseconds: 10_000_000_000) // 10 seconds

                if !Task.isCancelled {
                    monitorBackgroundTime()
                }
            }
        }
    }

    // MARK: - Job Management

    func startTranscriptionJob(
        recordingURL: URL,
        recordingName: String,
        engine: TranscriptionEngine,
        modelName: String? = nil,
        sourceAudioURL: URL? = nil,
        chunks: [AudioChunk]? = nil,
        localSpeakerLabelsConfiguration: LocalSpeakerLabelsConfiguration? = nil,
        transcriptCleanupEnabled: Bool? = nil
    ) async throws {
        try requireLoadedJobStore()
        let capturedSpeakerLabelsConfiguration = engine == .fluidAudio
            ? (localSpeakerLabelsConfiguration ?? LocalSpeakerLabelsConfiguration.currentUserChoice())
            : LocalSpeakerLabelsConfiguration()
        let capturedTranscriptCleanupEnabled = transcriptCleanupEnabled
            ?? TranscriptCleanupSettings.isEnabled()

        // Queue size limit
        let queuedCount = activeJobs.filter { $0.status == .queued }.count
        guard queuedCount < 20 else {
            throw BackgroundProcessingError.queueFull
        }

        // Ensure recording exists in Core Data (always use the original recording URL)
        let recordingId = try await ensureRecordingExists(recordingURL: recordingURL, recordingName: recordingName)
        _ = try requiredRecordingID(recordingId, for: recordingURL)

        let job = ProcessingJob(
            type: .transcription(engine: engine),
            recordingURL: recordingURL,
            recordingName: recordingName,
            modelName: modelName,
            sourceAudioURL: sourceAudioURL,
            chunks: chunks,
            localSpeakerLabelsConfiguration: capturedSpeakerLabelsConfiguration,
            transcriptCleanupEnabled: capturedTranscriptCleanupEnabled
        )

        // For transcription jobs, check if we need to replace an existing job
        try await addTranscriptionJob(job)
        await processNextJob()
    }

    @discardableResult
    func startSummarizationJob(
        recordingURL: URL,
        recordingName: String,
        engine: String,
        modelName: String? = nil,
        replacingSummaryId: UUID? = nil,
        promptTemplate: SummaryPromptTemplate? = nil,
        processingMode: MLXProcessingMode? = nil
    ) async throws -> UUID {
        try requireLoadedJobStore()

        // A summary job must attach to an existing recording. A throwing URL
        // lookup distinguishes a missing row from an unavailable store; neither
        // case may be turned into a job that later runs against an empty or
        // different library.
        guard let recording = try coreDataManager.fetchRecording(url: recordingURL),
              recording.id != nil else {
            throw BackgroundProcessingError.recordingIdentityUnavailable(recordingURL)
        }

        // Queue size limit
        let queuedCount = activeJobs.filter { $0.status == .queued }.count
        guard queuedCount < 20 else {
            throw BackgroundProcessingError.queueFull
        }

        let job = ProcessingJob(
            type: .summarization(engine: engine),
            recordingURL: recordingURL,
            recordingName: recordingName,
            modelName: modelName,
            summaryPromptTemplate: promptTemplate ?? SummaryPromptComposer.templateForNewSummary()
        )

        // Track old summary ID for regeneration (delete before saving new)
        if let oldSummaryId = replacingSummaryId {
            regenerationSummaryIds[job.id] = oldSummaryId
        }

        // Remove old terminal summarization jobs only after their durable
        // deletion succeeds. A failed read/delete must not make the new job
        // look like a clean replacement.
        let terminalJobs = activeJobs.filter { existingJob in
            if case .summarization = existingJob.type,
               existingJob.recordingPath == job.recordingPath,
               existingJob.status.isTerminal {
                return true
            }
            return false
        }
        for existingJob in terminalJobs {
            try removeSupersededJob(id: existingJob.id)
        }

        if engine == AIEngineType.mlxSwift.rawValue {
            UserDefaults.standard.set(
                (processingMode ?? MLXProcessingMode.current).rawValue, forKey: MLXProcessingMode.jobKey(job.id)
            )
        }
        try await addJob(job)
        await processNextJob(userAction: job.id)
        return job.id
    }

    private func restoreCoolingJobs() {
        for job in activeJobs where job.isPausedLocalSummary
            && UserDefaults.standard.bool(forKey: "mlxCooling.\(job.id)") {
            setCoolingResume(job.id, enabled: true)
        }
    }

    func setCoolingResume(_ id: UUID, enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "mlxCooling.\(id)")
        guard enabled else {
            coolingJobs.remove(id)
            return
        }
        coolingJobs.insert(id)
        guard coolingTask == nil else { return }
        coolingInterval = MLXCoolingInterval()
        coolingTask = Task { [weak self] in
            // Invalidate a Fair streak even for a brief thermal change between polls.
            let transitions = Task { @MainActor [weak self] in
                let changes = NotificationCenter.default
                    .notifications(named: ProcessInfo.thermalStateDidChangeNotification)
                    .map { _ in () }
                for await _ in changes {
                    guard !Task.isCancelled else { return }
                    self?.coolingInterval.thermalChange()
                }
            }
            defer {
                transitions.cancel()
                self?.coolingTask = nil
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                coolingJobs = coolingJobs.filter { id in
                    activeJobs.contains { $0.id == id && $0.isPausedLocalSummary }
                }
                if coolingJobs.isEmpty {
                    clearCoolingNotice()
                    return
                }
                await resumeIfCool()
            }
        }
    }

    private static let coolingNoticeID = "local-summary-ready"

    private func clearCoolingNotice() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.coolingNoticeID])
        center.removeDeliveredNotifications(withIdentifiers: [Self.coolingNoticeID])
    }

    private var coolingVisibility: MLXCoolingInterval.Visibility {
        #if os(iOS)
        switch UIApplication.shared.applicationState {
        case .active: return .active
        case .background: return .background
        default: return .inactive
        }
        #else
        return NSApplication.shared.isActive ? .active : .background
        #endif
    }

    private func resumeIfCool() async {
        switch coolingInterval.action(visibility: coolingVisibility, state: ProcessInfo.processInfo.thermalState) {
        case .wait: return
        case .withdraw:
            clearCoolingNotice()
            return
        case .notify:
            await sendNotification(
                title: "Summary ready to resume",
                body: "Open BisonNotes to continue your paused summary.",
                identifier: Self.coolingNoticeID
            )
            return
        case .resume: break
        }
        guard currentJob == nil, currentTaskHandle == nil,
              !activeJobs.contains(where: { $0.status == .queued && !isRecoveryJob($0.id) }),
              let id = activeJobs.first(where: { coolingJobs.contains($0.id) && $0.isPausedLocalSummary })?.id
        else { return }
        do {
            let skip = UserDefaults.standard.bool(forKey: MLXSummaryJob.key(id))
            try await retryLocalSummary(id: id, withoutThinking: skip, automatic: true)
            guard currentJob?.id == id, currentJob?.status == .processing else { return }
            await sendNotification(
                title: "Summary resumed",
                body: "BisonNotes is continuing your summary from saved progress."
            )
        } catch MLXInterruption.hot {
            coolingInterval = MLXCoolingInterval()
        } catch {
            setCoolingResume(id, enabled: false)
            await sendNotification(title: "Summary still paused", body: "Open Background Processing to retry.")
        }
    }

    func retryLocalSummary(
        id: UUID, withoutThinking: Bool, automatic: Bool = false, sectioned: Bool = false
    ) async throws {
        try requireLoadedJobStore()
        try MLXInterruption.checkTemperature()
        guard let job = activeJobs.first(where: { $0.id == id }), job.canRetryLocalSummary,
              currentJob?.id != id, !isRecoveryJob(id) else { throw BackgroundProcessingError.jobNotFound }
        guard !activeJobs.contains(where: {
            $0.id != id && $0.type.isSummarization && $0.recordingPath == job.recordingPath
                && ($0.status == .queued || $0.status == .processing)
        }) else {
            throw BackgroundProcessingError.processingFailed("A summary is already queued for this recording.")
        }
        guard activeJobs.filter({ $0.status == .queued }).count < 20 else {
            throw BackgroundProcessingError.queueFull
        }
        guard !sectioned || job.offersSectioned else { throw BackgroundProcessingError.jobNotFound }
        try await updateJob(job.withStatus(.queued).withProgress(0))
        if sectioned {
            UserDefaults.standard.set(MLXProcessingMode.sectioned.rawValue, forKey: MLXProcessingMode.jobKey(id))
        }
        setCoolingResume(id, enabled: false)
        MLXSummaryJob.setSkipThinking(withoutThinking, for: id)
        await processNextJob(userAction: automatic ? nil : id)
    }

    func cancelActiveJob() async {
        guard currentJob != nil else { return }

        // Cancel the running task — the Task's catch block will handle
        // status update, cleanup, and processing the next queued job
        if let currentTaskHandle {
            currentTaskHandle.cancel()
        } else if let currentJob {
            cancelledPreparationJobIDs.insert(currentJob.id)
        }
    }

    func cancelQueuedJob(id: UUID) async {
        guard let index = activeJobs.firstIndex(where: { $0.id == id && $0.status == .queued }) else { return }
        let cancelledJob = activeJobs[index].withStatus(.cancelled)
        do {
            try await updateJob(cancelledJob)
        } catch {
            AppLog.shared.backgroundProcessing(
                "Could not persist queued-job cancellation; job remains queued: \(error.localizedDescription)",
                level: .error
            )
        }
    }

    func cancelJob(id: UUID) async {
        if let paused = activeJobs.first(where: { $0.id == id && $0.isPausedLocalSummary }) {
            setCoolingResume(id, enabled: false)
            do {
                try await updateJob(paused.withStatus(.cancelled))
            } catch {
                jobLoadError = "Could not cancel the paused summary. \(error.localizedDescription)"
            }
            return
        }
        if let job = currentJob, job.id == id {
            await cancelActiveJob()
        } else if let task = externalTaskHandles[id] {
            task.cancel()
            if let index = activeJobs.firstIndex(where: { $0.id == id }) {
                let cancelledJob = activeJobs[index].withStatus(.cancelled)
                do {
                    try await updateJob(cancelledJob)
                    externalTaskHandles.removeValue(forKey: id)
                } catch {
                    AppLog.shared.backgroundProcessing(
                        "Could not persist external-job cancellation; job remains pending: \(error.localizedDescription)",
                        level: .error
                    )
                }
            }
        } else {
            await cancelQueuedJob(id: id)
        }
    }

    func getJobStatus(_ jobId: UUID) -> JobProcessingStatus {
        if let job = activeJobs.first(where: { $0.id == jobId }) {
            return job.status
        }
        return .failed("Job not found")
    }

    func getJobProgress(_ jobId: UUID) -> Double {
        if let job = activeJobs.first(where: { $0.id == jobId }) {
            return job.progress
        }
        return 0.0
    }

    func getCurrentJobProgress() -> Double {
        return currentJob?.progress ?? 0.0
    }

    func debugJobStatus() {
        AppLog.shared.backgroundProcessing("Debug Status: activeJobs=\(activeJobs.count), currentJob=\(currentJob != nil), status=\(processingStatus), bgTaskID=\(backgroundTaskID.rawValue)", level: .debug)

        for (index, job) in activeJobs.enumerated() {
            AppLog.shared.backgroundProcessing("Job \(index): status=\(job.status), progress=\(job.progress)", level: .debug)
        }
    }

    func removeCompletedJobs() async throws {
        // Remove from Core Data first. A failed read/save leaves the in-memory
        // list intact and therefore cannot report a successful cleanup.
        let removedJobIDs = Set(try coreDataManager.deleteCompletedProcessingJobIdentities().compactMap { $0 })
        removedJobIDs.forEach(MLXSummaryJob.clear)
        activeJobs.removeAll { removedJobIDs.contains($0.id) }
        removeRecoveryIssues(for: removedJobIDs)
    }

    // MARK: - External Job Tracking

    func trackExternalJob(_ job: ProcessingJob) async throws {
        AppLog.shared.backgroundProcessing("trackExternalJob: \(job.type.displayName) - activeJobs count before: \(activeJobs.count)", level: .debug)
        try await addJob(job)
        AppLog.shared.backgroundProcessing("trackExternalJob done: activeJobs count after: \(activeJobs.count)", level: .debug)
        objectWillChange.send()
    }

    func trackExternalTask(_ jobId: UUID, task: Task<Void, Never>) {
        externalTaskHandles[jobId] = task
    }

    func updateExternalJob(_ job: ProcessingJob) async throws {
        AppLog.shared.backgroundProcessing("updateExternalJob: status=\(job.status.displayName), activeJobs count: \(activeJobs.count)", level: .debug)
        try await updateJob(job)
        // Clean up task handle if job is terminal
        if job.status.isTerminal {
            externalTaskHandles.removeValue(forKey: job.id)
        }
        objectWillChange.send()
    }

    // MARK: - Helper Methods

    private func getEngineString(from jobType: JobType) -> String {
        switch jobType {
        case .transcription(let engine):
            return engine.rawValue
        case .summarization(let engine):
            return engine
        }
    }

    // MARK: - Private Job Management

    private func addJob(_ job: ProcessingJob) async throws {
        // Check for existing jobs for the same recording to prevent duplicates
        let existingJobs = activeJobs.filter { existingJob in
            existingJob.recordingPath == job.recordingPath &&
            existingJob.type.displayName == job.type.displayName &&
            (existingJob.status == .queued || existingJob.status == .processing)
        }

        if !existingJobs.isEmpty {
            AppLog.shared.backgroundProcessing("Job already exists for \(job.type.displayName). Skipping duplicate. Existing: \(existingJobs.map { "\($0.id) status=\($0.status.displayName)" })")
            return
        }
        AppLog.shared.backgroundProcessing("addJob: adding \(job.type.displayName) id=\(job.id)", level: .debug)

        // `createProcessingJob` writes the canonical queued state. Do not issue
        // a second save just to copy the same initial values: if that redundant
        // save failed, the durable row could exist while this caller had no
        // successful enqueue acknowledgement.
        _ = try coreDataManager.createProcessingJob(
            id: job.id,
            jobType: job.type.displayName,
            engine: getEngineString(from: job.type),
            recordingURL: job.recordingURL,
            recordingName: job.recordingName,
            modelName: job.persistedModelNameValue
        )

        activeJobs.append(job)
    }

    /// A failed lookup or deletion must leave the job and its recovery notice intact.
    func removeSupersededJob(id: UUID) throws {
        if let entry = try coreDataManager.fetchProcessingJob(id: id) {
            try coreDataManager.deleteProcessingJob(entry)
        }
        MLXSummaryJob.clear(id)
        activeJobs.removeAll { $0.id == id }
        if isRecoveryJob(id) {
            removeRecoveryIssues(for: [id])
            AppLog.shared.backgroundProcessing("job_recovery_cleared id=\(id.uuidString) reason=replaced")
        }
    }

    private func addTranscriptionJob(_ job: ProcessingJob) async throws {
        // For transcription jobs, we want to allow reruns by replacing existing completed/failed jobs
        let existingJobs = activeJobs.filter { existingJob in
            existingJob.recordingPath == job.recordingPath &&
            existingJob.type.isTranscription
        }

        // Remove any existing transcription jobs for this recording (to allow reruns)
        for existingJob in existingJobs {
            AppLog.shared.backgroundProcessing("Removing existing transcription job to allow rerun")

            try removeSupersededJob(id: existingJob.id)
        }

        // `createProcessingJob` writes the canonical queued state. Keep the
        // in-memory enqueue acknowledgement behind that one durable save.
        _ = try coreDataManager.createProcessingJob(
            id: job.id,
            jobType: job.type.displayName,
            engine: getEngineString(from: job.type),
            recordingURL: job.recordingURL,
            recordingName: job.recordingName,
            modelName: job.persistedModelNameValue
        )

        activeJobs.append(job)
        AppLog.shared.backgroundProcessing("Added new transcription job (replacing existing job)")
    }

    private func updateJob(_ updatedJob: ProcessingJob) async throws {
        guard activeJobs.contains(where: { $0.id == updatedJob.id }) else { return }
        guard let jobEntry = try coreDataManager.fetchProcessingJob(id: updatedJob.id) else {
            throw BackgroundProcessingError.jobNotFound
        }

        jobEntry.status = updatedJob.status.displayName
        jobEntry.progress = updatedJob.progress
        jobEntry.completionTime = updatedJob.status.isTerminal ? Date() : updatedJob.completionTime
        jobEntry.error = updatedJob.status.errorMessage
        try coreDataManager.updateProcessingJob(jobEntry)
        if updatedJob.type.isSummarization && (updatedJob.status == .completed || updatedJob.status.isCancelled) {
            MLXSummaryJob.clear(updatedJob.id)
        }

        // Durable state is the authorization point for the in-memory state.
        if let index = activeJobs.firstIndex(where: { $0.id == updatedJob.id }) {
            activeJobs[index] = updatedJob
        }
        if updatedJob.id == currentJob?.id {
            currentJob = updatedJob
            processingStatus = updatedJob.status
        }
    }

    private func failUnfinishedJobsAfterCrash() {
        let message = BackgroundProcessingCrashRecoveryPolicy.failureMessage
        var failedCount = 0
        var reconciledJobs: [ProcessingJob] = []

        for job in activeJobs {
            guard !job.status.isTerminal else {
                reconciledJobs.append(job)
                continue
            }

            let failedJob = job.withStatus(
                BackgroundProcessingCrashRecoveryPolicy.statusAfterLaunch(
                    status: job.status,
                    previousSessionCrashed: previousSessionCrashed
                )
            )

            do {
                guard let jobEntry = try coreDataManager.fetchProcessingJob(id: failedJob.id) else {
                    throw BackgroundProcessingError.jobNotFound
                }
                jobEntry.status = failedJob.status.displayName
                jobEntry.progress = failedJob.progress
                jobEntry.error = message
                jobEntry.completionTime = failedJob.completionTime
                try coreDataManager.updateProcessingJob(jobEntry)
                reconciledJobs.append(failedJob)
                failedCount += 1
            } catch {
                // Do not make an in-memory failed job look durable when the
                // crash reconciliation save failed. Withhold all auto-resume
                // work for this session and leave the original state visible.
                reconciledJobs.append(job)
                jobLoadError = "Processing jobs could not be reconciled: \(error.localizedDescription)"
                AppLog.shared.backgroundProcessing(
                    "Could not persist crash reconciliation for job \(job.id): \(error.localizedDescription)",
                    level: .error
                )
            }
        }
        activeJobs = reconciledJobs

        if failedCount > 0 {
            processingStatus = .ready
            currentJob = nil
            AppLog.shared.backgroundProcessing("Marked \(failedCount) unfinished job(s) failed after crash to prevent automatic restart", level: .error)
        }
    }

    func processNextJob(userAction: UUID? = nil) async {
        guard canUseLoadedJobStore else {
            AppLog.shared.backgroundProcessing(
                "Job execution withheld because processing-job storage is unavailable",
                level: .fault
            )
            return
        }
        // Don't start a new job if one is already running
        guard currentJob == nil, currentTaskHandle == nil else { return }

        // Find the next queued job
        guard let nextJob = activeJobs.first(where: { $0.status == .queued && !isRecoveryJob($0.id) }) else {
            processingStatus = .ready
            await endBackgroundTask()
            return
        }

        // Job-list edits can clear currentJob while its task is still running.
        // Hold cleanup through preparation and the executing task's actual exit:
        // the hold is ended here on any early return, and handed to the task
        // (this reference cleared) once the task owns it.
        var preparationGate = nextJob.type.isTranscription
            ? transcriptCleanupQueue.beginTranscription()
            : nil
        defer { preparationGate?.end() }

        currentJob = nextJob
        processingStatus = .processing

        // Start background task
        await beginBackgroundTask()

        // Update job status to processing
        let processingJob = nextJob.withStatus(.processing)
        do {
            try await updateJob(processingJob)
        } catch {
            AppLog.shared.backgroundProcessing(
                "Could not persist processing state for \(nextJob.type.displayName); execution withheld: \(error.localizedDescription)",
                level: .error
            )
            jobLoadError = "Processing could not start because the job state could not be saved."
            cancelledPreparationJobIDs.remove(nextJob.id)
            currentJob = nil
            processingStatus = .ready
            await endBackgroundTask()
            return
        }

        // Clear All Jobs can run while preparation is suspended. A removed
        // reservation must not start executing after the list has been cleared.
        guard currentJob?.id == nextJob.id else {
            // A replacement reservation may already own the shared protection.
            if currentJob == nil, currentTaskHandle == nil {
                await endBackgroundTask()
            }
            return
        }

        AppLog.shared.backgroundProcessing("Starting job: \(nextJob.type.displayName), engine=\(nextJob.type.engineName)\(nextJob.modelName.map { ", model=\($0)" } ?? ""), fileExists=\(FileManager.default.fileExists(atPath: nextJob.audioSourceURL.path))")

        // Store the task handle so it can be cancelled
        let taskGate = preparationGate
        preparationGate = nil
        currentTaskHandle = Task {
            defer { taskGate?.end() }
            let continued = processingJob.usesLocalGPU ? MLXContinuedProcessing() : nil
            var completionStatePersisted = false
            // Whether the job's output is already durable. Distinct from
            // `completionStatePersisted`, which is whether that success was
            // acknowledged — the window between them is real work that must not
            // be reported as a failure.
            var outputCommitted = false
            do {
                if cancelledPreparationJobIDs.remove(nextJob.id) != nil {
                    throw CancellationError()
                }
                try Task.checkCancellation()

                // Apply battery-aware processing settings
                await applyBatteryOptimization(for: processingJob)

                try Task.checkCancellation()

                switch nextJob.type {
                case .transcription(let engine):
                    AppLog.shared.backgroundProcessing("Processing transcription job with \(engine.rawValue)")
                    // Acquiring the transcription gate paused cleanup; let
                    // it unwind and release its model before ASR loads.
                    await taskGate?.waitForCleanupToUnwind()
                    try await processTranscriptionJob(processingJob, engine: engine)
                    outputCommitted = true
                case .summarization(let engine):
                    AppLog.shared.backgroundProcessing("Processing summarization job with \(engine)")
                    continuedSummary = continued
                    defer {
                        continued?.finish(success: outputCommitted)
                        continuedSummary = nil
                    }
                    try await continued?.start(userInitiated: userAction == nextJob.id)
                    if continued?.running == true { await endBackgroundTask() }
                    try await processSummarizationJob(processingJob, engine: engine)
                    outputCommitted = true
                }

                // No cancellation check from here on: the transcript or
                // summary is durable, so a cancel or an interruption that
                // arrives now must not mark the job as unfinished. Resuming
                // it would re-run the transcription or pay for the summary
                // again.

                // Job completed successfully
                let completedJob = processingJob.withStatus(.completed).withProgress(1.0)
                try await updateJob(completedJob)
                completionStatePersisted = true
                // A cancel that arrived after the commit was not acted on;
                // its reason must not be read by the next job's cancellation.
                cancellationReason = nil

                AppLog.shared.backgroundProcessing("Job completed: \(nextJob.type.displayName)")

                let completionTitle: String
                let completionBody: String
                switch nextJob.type {
                case .transcription:
                    completionTitle = "Transcription Complete"
                    completionBody = "Successfully transcribed \(nextJob.recordingName)"
                case .summarization:
                    completionTitle = "Summarization Complete"
                    completionBody = "Successfully summarized \(nextJob.recordingName)"
                }
                await sendNotification(title: completionTitle, body: completionBody)

                // Post-processing cleanup
                await performCleanupTasks(for: processingJob)
                await updateFileMetadata(for: processingJob)

            } catch let failure as MLXStageFailure {
                cancellationReason = nil
                if let latest = activeJobs.first(where: { $0.id == nextJob.id }), latest.status == .processing {
                    do {
                        let message = failure.localizedDescription
                        try await updateJob(latest.withStatus(.failed(message)))
                        AppLog.shared.summarization("[MLX] " + message, level: .error)
                        await sendNotification(title: "Local Summary Stopped", body: message)
                    } catch {
                        jobLoadError = "Could not save the stopped summary job. \(error.localizedDescription)"
                    }
                }
            } catch let interruption as MLXInterruption {
                cancellationReason = nil
                if let latest = activeJobs.first(where: { $0.id == nextJob.id }), latest.status == .processing {
                    do {
                        // Only the thermal watchdog may requeue a paused local summary.
                        let paused = latest.withStatus(.failed(interruption.rawValue))
                        try await updateJob(paused)
                        let away = continued?.enteredBackground == true || coolingVisibility != .active
                        let resume = paused.isPausedLocalSummary && !Task.isCancelled
                            && interruption.shouldResumeAutomatically(leftForeground: away)
                        if resume { setCoolingResume(latest.id, enabled: true) }
                        if interruption == .hot {
                            await sendNotification(
                                title: "Summary paused for cooling",
                                body: "Open BisonNotes to resume when cool. See Background Processing for details."
                            )
                        } else if !resume {
                            // The watchdog sends a single ready notice for automatic GPU pauses.
                            await sendNotification(title: "Local Summary Paused", body: interruption.rawValue)
                        }
                    } catch {
                        jobLoadError = "Could not save the paused summary job. \(error.localizedDescription)"
                    }
                }
            } catch is CancellationError {
                // If the job was already moved to a terminal state (e.g., timed out by the
                // stale job monitor), don't overwrite it — just clear the cancellation reason.
                let currentStatus = activeJobs.first(where: { $0.id == nextJob.id })?.status
                if let currentStatus, currentStatus.isTerminal {
                    AppLog.shared.backgroundProcessing("Job already terminal (\(currentStatus.displayName)): \(nextJob.type.displayName)")
                    cancellationReason = nil
                } else if let reason = cancellationReason {
                    let interruptedJob = processingJob.withStatus(.interrupted(reason))
                    do {
                        try await updateJob(interruptedJob)
                        AppLog.shared.backgroundProcessing("Job interrupted (\(reason)): \(nextJob.type.displayName)")

                        // Send detailed notification only after the interrupted
                        // state is durable.
                        let jobTypeDesc = switch nextJob.type {
                        case .transcription: "Transcription"
                        case .summarization: "Summarization"
                        }
                        let modelInfo = nextJob.modelName.map { " (\($0))" } ?? ""
                        await sendNotification(
                            title: "\(jobTypeDesc) Paused",
                            body: "\(nextJob.recordingName) — \(nextJob.type.engineName)\(modelInfo). Open the app to resume."
                        )
                    } catch {
                        jobLoadError = "The interrupted job state could not be saved; it remains pending for retry."
                        AppLog.shared.backgroundProcessing(
                            "Could not persist interrupted job state: \(error.localizedDescription)",
                            level: .error
                        )
                    }
                    cancellationReason = nil
                } else {
                    let cancelledJob = processingJob.withStatus(.cancelled)
                    do {
                        try await updateJob(cancelledJob)
                        AppLog.shared.backgroundProcessing("Job cancelled: \(nextJob.type.displayName)")
                    } catch {
                        jobLoadError = "The cancelled job state could not be saved; it remains pending for retry."
                        AppLog.shared.backgroundProcessing(
                            "Could not persist cancelled job state: \(error.localizedDescription)",
                            level: .error
                        )
                    }
                }

            } catch {
                // Clear any stale cancellation reason so it doesn't leak to the next job.
                cancellationReason = nil

                // If the job was already moved to a terminal state (e.g., timed out by the
                // stale job monitor), don't overwrite it or attempt recovery.
                let currentStatus = activeJobs.first(where: { $0.id == nextJob.id })?.status
                if let currentStatus, currentStatus.isTerminal {
                    AppLog.shared.backgroundProcessing("Job already terminal (\(currentStatus.displayName)): \(nextJob.type.displayName), error was: \(error.localizedDescription)", level: .error)
                } else if outputCommitted, !completionStatePersisted {
                    // The transcript or summary is already durable and only its
                    // acknowledgement failed. Marking the job failed here would
                    // invite a retry that re-runs the transcription or issues
                    // another billable provider request, and could replace a
                    // result that is already valid — so record the pending
                    // acknowledgement instead of running the failure path. The
                    // job stays non-terminal and is quarantined for review on the
                    // next cold load, and the source file is retained below.
                    jobLoadError = "Processing finished for \(nextJob.recordingName), but the completed "
                        + "state could not be saved. The result was kept; review it before retrying."
                    AppLog.shared.backgroundProcessing(
                        "Completed output retained but its terminal state could not be saved for "
                            + "\(nextJob.type.displayName): \(error.localizedDescription)",
                        level: .fault
                    )
                } else {
                    let failedJob = processingJob.withStatus(.failed(error.localizedDescription))
                    do {
                        try await updateJob(failedJob)
                        AppLog.shared.backgroundProcessing("Job failed: \(nextJob.type.displayName), error: \(error.localizedDescription)", level: .error)

                        // Save detailed error log and run failure recovery only
                        // after the failed state itself is durable.
                        await saveErrorLog(for: processingJob, error: error)
                        await handleJobFailure(processingJob, error: error)
                        await sendNotification(
                            title: "Processing Failed",
                            body: "Failed to process \(nextJob.recordingName): \(error.localizedDescription)"
                        )
                    } catch {
                        jobLoadError = "The failed job state could not be saved; no cleanup or retry acknowledgement was issued."
                        AppLog.shared.backgroundProcessing(
                            "Could not persist failed job state: \(error.localizedDescription)",
                            level: .error
                        )
                    }
                }
            }

            // A source file is disposable only after the successful terminal
            // job state has been persisted. Failed/cancelled state saves retain
            // the source for retry or support recovery.
            if completionStatePersisted {
                cleanupSourceAudio(for: nextJob)
            }

            // Clear current job and task handle
            regenerationSummaryIds.removeValue(forKey: nextJob.id)
            currentJob = nil
            currentTaskHandle = nil

            // Check if there are more queued jobs before ending background task
            let hasMoreJobs = activeJobs.contains(where: { $0.status == .queued })
            if hasMoreJobs {
                // Refresh the background task timer between jobs instead of end+restart
                // This avoids audio session teardown/setup overhead
                await refreshBackgroundTask()
            } else {
                await endBackgroundTask()
                TemporaryFileCleanupService.shared.cleanupStaleFiles(maxAge: 30 * 60)
            }

            // Process next queued job
            await processNextJob()
        }
    }

    private func applyBatteryOptimization(for job: ProcessingJob) async {
        // Apply battery-aware settings based on current conditions
        if performanceOptimizer.batteryInfo.shouldOptimizeForBattery {
            AppLog.shared.backgroundProcessing("Applying battery optimization for job")

            // Reduce processing frequency
            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms delay

            // Use lower quality settings for battery optimization
            if case .transcription(let engine) = job.type {
                // Adjust engine settings for battery optimization
                AppLog.shared.backgroundProcessing("Using battery-optimized settings for \(engine.rawValue)")
            }
        }
    }

    private func processTranscriptionJob(_ job: ProcessingJob, engine: TranscriptionEngine) async throws {
        let diskWriteSignpost = DiskWriteSignposts.begin(.transcription)
        defer { DiskWriteSignposts.end(diskWriteSignpost) }
        #if DEBUG
        if let transcriptionProcessorForTesting {
            try await transcriptionProcessorForTesting(job, engine)
            return
        }
        #endif
        EnhancedLogger.shared.logBackgroundJobStart(job)

        try Task.checkCancellation()

        // Freeze the two user choices once for this completed Parakeet job.
        // The choice was captured when the job was enqueued and survives
        // status/progress copies and relaunch. Non-Fluid jobs fail closed off.
        let localSpeakerLabelsConfiguration = engine == .fluidAudio
            ? job.localSpeakerLabelsConfiguration
            : nil

        // Resolve the original recording before any transcription work can produce data to save.
        let recordingId = try resolveRecordingID(for: job.recordingURL)
        // Filled in from the ASR result below when the engine reports its own
        // language. Background jobs go through `transcribeChunk` rather than
        // `transcribeAudioFile`, so this path has to collect the metadata
        // itself instead of inheriting the configuration the direct paths build.
        var detectedLanguageCode: String?

        // Use the source audio URL (cleaned file) if available, otherwise the recording URL
        let audioURL = job.audioSourceURL
        if job.sourceAudioPath != nil {
            AppLog.shared.backgroundProcessing("Using cleaned audio source for job", level: .debug)
        }

        // Update progress
        let progressJob = job.withProgress(0.1)
        try await updateJob(progressJob)

        // Get chunks or create them if needed
        let chunks: [AudioChunk]
        if let existingChunks = job.chunks {
            chunks = existingChunks
            EnhancedLogger.shared.logBackgroundProcessing("Using existing chunks: \(chunks.count)", level: .debug)
        } else {
            // Check if chunking is needed
            let needsChunking = try await chunkingService.shouldChunkFile(audioURL, for: engine)

            if needsChunking {
                EnhancedLogger.shared.logBackgroundProcessing("File needs chunking for \(engine.rawValue)", level: .info)
                let chunkingResult = try await chunkingService.chunkAudioFile(audioURL, for: engine)
                chunks = chunkingResult.chunks
            } else {
                // Create a single "chunk" for the whole file
                let fileInfo = try await chunkingService.getAudioFileInfo(audioURL)
                chunks = [AudioChunk(
                    originalURL: audioURL,
                    chunkURL: audioURL,
                    sequenceNumber: 0,
                    startTime: 0,
                    endTime: fileInfo.duration,
                    fileSize: fileInfo.fileSize
                )]
            }
        }

        // Update progress after chunking
        let chunkingProgressJob = job.withProgress(0.2)
        try await updateJob(chunkingProgressJob)

        // Process each chunk
        var transcriptChunks: [TranscriptChunk] = []
        let totalChunks = chunks.count

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            EnhancedLogger.shared.logBackgroundProcessing(
                "Transcription chunk progress: \(index + 1)/\(totalChunks)",
                level: .debug
            )

            // Update progress for this chunk
            let chunkProgress = 0.2 + (0.7 * Double(index) / Double(totalChunks))
            let chunkProgressJob = job.withProgress(chunkProgress)
            try await updateJob(chunkProgressJob)

            // Send progress notification for significant progress updates
            if index == 0 || index == totalChunks / 2 || index == totalChunks - 1 {
                await sendProgressNotification(for: chunkProgressJob)
            }

            if engine == .fluidAudio,
               index == totalChunks - 1,
               chunk.chunkURL != chunk.originalURL,
               chunk.duration < Self.fluidAudioMinimumTranscribableDuration {
                AppLog.shared.backgroundProcessing(
                    "Skipping final FluidAudio chunk under SDK minimum: seq=\(chunk.sequenceNumber), duration=\(chunk.duration)s",
                    level: .debug
                )
                continue
            }

            // Transcribe the chunk
            let transcriptResult = try await transcribeChunk(chunk, engine: engine, recordingId: recordingId)
            detectedLanguageCode = detectedLanguageCode ?? transcriptResult.languageCode

            // Create transcript chunk
            let transcriptChunk = chunkingService.createTranscriptChunk(
                from: transcriptResult.fullText,
                audioChunk: chunk,
                segments: transcriptResult.segments,
                timedWords: transcriptResult.timedWords
            )

            transcriptChunks.append(transcriptChunk)

            EnhancedLogger.shared.logBackgroundProcessing("Chunk \(index + 1) transcribed: \(transcriptResult.fullText.count) characters", level: .debug)
        }

        let shouldReassemble = transcriptChunks.count > 1
            || (engine == .fluidAudio && localSpeakerLabelsConfiguration?.isEnabled == true)
        var speakerLabelWarning: LocalSpeakerLabelWarning?
        var transcriptCleanupWarning: TranscriptCleanupWarning?

        var finalTranscriptData: TranscriptData?

        if shouldReassemble {
            EnhancedLogger.shared.logBackgroundProcessing(
                "Reassembling transcript from \(transcriptChunks.count) chunks",
                level: .info
            )

            let reassemblyResult = try await chunkingService.reassembleTranscript(
                from: transcriptChunks,
                originalURL: job.recordingURL,
                recordingName: job.recordingName,
                recordingDate: Date(), // TODO: Get actual recording date
                recordingId: recordingId,
                engine: engine
            )
            var transcriptData = reassemblyResult.transcriptData

            if engine == .fluidAudio,
               let configuration = localSpeakerLabelsConfiguration,
               configuration.isEnabled {
                let baseResult = TranscriptionResult(
                    fullText: transcriptData.plainText,
                    segments: transcriptData.segments,
                    processingTime: reassemblyResult.reassemblyTime,
                    chunkCount: transcriptChunks.count,
                    success: true,
                    error: nil,
                    timedWords: reassemblyResult.timedWords,
                    speakerMappings: transcriptData.speakerMappings
                )
                let labeledResult = try await localSpeakerLabelingCoordinator.apply(
                    to: baseResult,
                    configuration: configuration,
                    sourceAudioURL: audioURL,
                    audioDuration: chunks.map(\.endTime).max() ?? 0,
                    unloadASRBeforeDiarization: {
                        await MainActor.run {
                            FluidAudioManager.shared.unloadModel()
                        }
                    }
                )
                try Task.checkCancellation()
                speakerLabelWarning = labeledResult.speakerLabelWarning

                let knownSpeakerIDs = Set(
                    labeledResult.segments
                        .map(\.speaker)
                        .filter { !$0.isEmpty && $0 != "Speaker" && $0 != "Unknown" }
                )
                let labelOutcome = speakerLabelWarning == nil && !knownSpeakerIDs.isEmpty
                    ? "applied"
                    : "fallback"
                let warningDescription = speakerLabelWarning.map { String(describing: $0) } ?? "none"
                AppLog.shared.backgroundProcessing(
                    "Local speaker labels outcome: method=\(configuration.method.rawValue), "
                        + "outcome=\(labelOutcome), timedWords=\(reassemblyResult.timedWords?.count ?? 0), "
                        + "segments=\(labeledResult.segments.count), knownSpeakers=\(knownSpeakerIDs.count), "
                        + "mappings=\(labeledResult.speakerMappings?.count ?? 0), warning=\(warningDescription)",
                    level: .info
                )

                if speakerLabelWarning == nil {
                    transcriptData = transcriptData.updatedTranscript(
                        segments: labeledResult.segments,
                        speakerMappings: labeledResult.speakerMappings ?? transcriptData.speakerMappings
                    )
                }
            }

            finalTranscriptData = transcriptData
        } else if let firstChunk = transcriptChunks.first {
            // Preserve the existing direct single-chunk save path for default-off
            // FluidAudio and for every non-Fluid engine.
            let transcriptData = TranscriptData(
                recordingId: recordingId,
                recordingURL: job.recordingURL,
                recordingName: job.recordingName,
                recordingDate: Date(), // TODO: Get actual recording date
                segments: firstChunk.segments,
                engine: engine
            )

            finalTranscriptData = transcriptData
        }

        // Validate the ASR result before anything is made durable. Running this
        // after `saveTranscript` committed an empty transcript, fired
        // `onTranscriptionCompleted`, and only then failed the job — leaving the
        // recording showing a transcript the user was told had failed, and a
        // retry that would overwrite the committed row.
        let hasTranscriptContent = transcriptChunks.contains {
            !$0.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !hasTranscriptContent {
            AppLog.shared.backgroundProcessing("Transcription job completed but no transcript content found! Total chunks: \(transcriptChunks.count)", level: .error)
        }

        // Cleanup is a final-result operation on the saved transcript. Only the
        // model-free checks run here; the cleanup itself is queued after the
        // save, so a slow pass can no longer delay the transcript, and
        // backgrounding or a kill can no longer lose it.
        if hasTranscriptContent, let finalTranscriptData {
            let cleanupRequest = await transcriptCleanupCoordinator.automaticRequest(
                segments: finalTranscriptData.segments,
                enabled: job.transcriptCleanupEnabled,
                languageCode: detectedLanguageCode
            )
            if let warning = cleanupRequest.warning {
                transcriptCleanupWarning = warning
                AppLog.shared.backgroundProcessing(
                    "Transcript cleanup not queued: recording=\(recordingId.uuidString), category=\(warning.logCategory)",
                    level: .info
                )
            }

            try Task.checkCancellation()
            // The recording row being gone is the only reason to drop a completed
            // transcription: there is nothing left to attach it to.
            guard try coreDataManager.fetchRecording(id: recordingId) != nil else {
                AppLog.shared.backgroundProcessing(
                    "Discarded the completed transcription because the recording was deleted: "
                        + "recording=\(recordingId.uuidString)",
                    level: .info
                )
                throw BackgroundProcessingError.recordingDeletedDuringProcessing
            }
            // Raw ASR text: transcription never cleans, and saving replaces
            // the previous transcript's segments, cleaned values included.
            try saveTranscript(
                finalTranscriptData,
                speakerLabelWarning: speakerLabelWarning,
                cleanupWarning: transcriptCleanupWarning
            )

            // Post-commit: the previous transcript's cleanup state is stale
            // whether or not this one is cleaned.
            transcriptCleanupQueue.transcriptSaved(recordingId: recordingId, request: cleanupRequest)
        }

        if chunks.contains(where: { $0.chunkURL != $0.originalURL }) {
            do {
                try await chunkingService.cleanupChunks(chunks)
            } catch {
                AppLog.shared.backgroundProcessing("Chunk cleanup failed after transcription: \(error.localizedDescription)", level: .error)
            }
        }

        // Nothing was saved above when there is no content, so this failure is
        // raised on an uncommitted job — the chunk cleanup still runs first.
        guard hasTranscriptContent else {
            throw BackgroundProcessingError.processingFailed("Transcription completed but generated no content")
        }

        AppLog.shared.backgroundProcessing("Transcription job completed with valid content")
    }

    private func transcribeChunk(_ chunk: AudioChunk, engine: TranscriptionEngine, recordingId: UUID) async throws -> TranscriptionResult {
        AppLog.shared.backgroundProcessing("Starting transcription of chunk with engine: \(engine.rawValue)", level: .debug)
        AppLog.shared.backgroundProcessing("Chunk details: seq=\(chunk.sequenceNumber), duration=\(chunk.duration)s, size=\(chunk.fileSize) bytes, isWholeFile=\(chunk.originalURL == chunk.chunkURL)", level: .debug)

        // Verify chunk file exists and has content
        guard FileManager.default.fileExists(atPath: chunk.chunkURL.path) else {
            let error = BackgroundProcessingError.fileNotFound("A temporary audio chunk is unavailable")
            AppLog.shared.backgroundProcessing("A temporary audio chunk is unavailable", level: .error)
            throw error
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: chunk.chunkURL.path)[.size] as? Int64) ?? 0
        if fileSize == 0 {
            let error = BackgroundProcessingError.invalidAudioFormat("A temporary audio chunk is empty")
            AppLog.shared.backgroundProcessing("A temporary audio chunk is empty", level: .error)
            throw error
        }

        AppLog.shared.backgroundProcessing("Chunk file verified: \(fileSize) bytes, duration: \(chunk.duration)s", level: .debug)

        let startTime = Date()
        do {
            let result: TranscriptionResult

            switch engine {
            case .notConfigured:
                throw BackgroundProcessingError.processingFailed("Transcription engine not configured. Please configure a transcription engine in Settings.")
            case .whisper:
                let config = getWhisperConfig()
                let service = WhisperService(config: config, chunkingService: chunkingService)

                // CRITICAL: Disable Wyoming client background task management since we're already managing it
                service.disableWyomingBackgroundTaskManagement()

                result = try await service.transcribeAudio(url: chunk.chunkURL, recordingId: recordingId)

            case .fluidAudio:
                AppLog.shared.backgroundProcessing("Using FluidAudio (Parakeet) for transcription")
                let fluidAudioManager = FluidAudioManager.shared
                guard fluidAudioManager.isAvailableInCurrentBuild else {
                    throw BackgroundProcessingError.processingFailed("FluidAudio SDK is not available in this build.")
                }
                guard fluidAudioManager.isModelReady else {
                    throw BackgroundProcessingError.processingFailed("On-device model not downloaded. Please download the Parakeet model in Settings > Transcription > On Device.")
                }
                let timedOutput = try await fluidAudioManager.transcribeWithTimingData(audioURL: chunk.chunkURL)
                result = timedOutput.result.with(timedWords: timedOutput.timedWords)

            case .mistralAI:
                AppLog.shared.backgroundProcessing("Using Mistral AI for transcription")
                let config = getMistralTranscribeConfig()
                let service = MistralTranscribeService(config: config, chunkingService: chunkingService)
                let mistralResult = try await service.transcribeAudioFile(at: chunk.chunkURL, recordingId: recordingId)
                result = TranscriptionResult(
                    fullText: mistralResult.transcriptText,
                    segments: mistralResult.segments,
                    processingTime: mistralResult.processingTime,
                    chunkCount: 1,
                    success: mistralResult.success,
                    error: mistralResult.error
                )

            }

            let processingTime = Date().timeIntervalSince(startTime)
            AppLog.shared.backgroundProcessing("Transcription completed in \(String(format: "%.1f", processingTime))s")

            // Validate result
            if result.fullText.isEmpty {
                AppLog.shared.backgroundProcessing("Transcription result is empty. Success: \(result.success), Segments: \(result.segments.count)\(result.error.map { ", error: \($0.localizedDescription)" } ?? "")")
                if result.success && result.segments.count > 0 {
                    AppLog.shared.backgroundProcessing("Audio chunk contains no speech content (silent or background noise)", level: .debug)
                } else {
                    AppLog.shared.backgroundProcessing("Empty result may indicate processing error or invalid audio format", level: .error)
                }

                // Return a result indicating no speech detected instead of empty transcription
                return TranscriptionResult(
                    fullText: "[No speech detected in this audio segment]",
                    segments: result.segments,
                    processingTime: result.processingTime,
                    chunkCount: result.chunkCount,
                    success: true,
                    error: nil
                )
            } else {
                AppLog.shared.backgroundProcessing("Transcription successful: \(result.fullText.count) characters, \(result.segments.count) segments")
            }

            return result

        } catch is CancellationError {
            AppLog.shared.backgroundProcessing("Transcription cancelled for \(engine.rawValue)")
            throw CancellationError()
        } catch {
            let processingTime = Date().timeIntervalSince(startTime)
            AppLog.shared.backgroundProcessing("Transcription failed after \(String(format: "%.1f", processingTime))s: \(error.localizedDescription)", level: .error)

            // Re-throw with more context
            throw BackgroundProcessingError.processingFailed("Transcription failed for \(engine.rawValue): \(error.localizedDescription)")
        }
    }

    // MARK: - Configuration Helpers

    private func getMistralTranscribeConfig() -> MistralTranscribeConfig {
        let apiKey = KeychainSecretStore.shared.string(forKey: KeychainSecretStore.mistralAPIKey) ?? ""
        let modelString = UserDefaults.standard.string(forKey: "mistralTranscribeModel") ?? MistralTranscribeModel.voxtralMiniLatest.rawValue
        let baseURL = UserDefaults.standard.string(forKey: "mistralBaseURL") ?? "https://api.mistral.ai/v1"
        let diarize = UserDefaults.standard.bool(forKey: "mistralTranscribeDiarize")
        let language = UserDefaults.standard.string(forKey: "mistralTranscribeLanguage") ?? ""

        let model = MistralTranscribeModel(rawValue: modelString) ?? .voxtralMiniLatest

        return MistralTranscribeConfig(
            apiKey: apiKey,
            model: model,
            baseURL: baseURL,
            diarize: diarize,
            language: language.isEmpty ? nil : language
        )
    }

    private func getWhisperConfig() -> WhisperConfig {
        let serverURL = UserDefaults.standard.string(forKey: "whisperServerURL") ?? "localhost"
        let port = UserDefaults.standard.integer(forKey: "whisperPort")
        let protocolString = UserDefaults.standard.string(forKey: "whisperProtocol") ?? WhisperProtocol.rest.rawValue
        let selectedProtocol = WhisperProtocol(rawValue: protocolString) ?? .rest

        AppLog.shared.backgroundProcessing("Whisper config: port=\(port), protocol=\(selectedProtocol.rawValue)", level: .debug)

        // Use default port if not set (UserDefaults.integer returns 0 if key doesn't exist)
        let effectivePort = port > 0 ? port : (selectedProtocol == .wyoming ? 10300 : 9000)

        // Ensure URL format matches protocol
        var processedServerURL = serverURL
        if selectedProtocol == .rest && !serverURL.hasPrefix("http://") && !serverURL.hasPrefix("https://") {
            processedServerURL = "http://" + serverURL
        }

        return WhisperConfig(
            serverURL: processedServerURL,
            port: effectivePort,
            whisperProtocol: selectedProtocol
        )
    }

    private func ensureRecordingExists(recordingURL: URL, recordingName: String) async throws -> UUID {
        guard let appCoordinator = enhancedFileManager.getCoordinator() else {
            throw BackgroundProcessingError.persistenceUnavailable(
                "App data coordinator is unavailable for recording persistence"
            )
        }

        // Check if recording already exists. A failed read must not look like
        // an absent row and authorize a second recording identity.
        if let recording = try appCoordinator.coreDataManager.fetchRecording(url: recordingURL),
           let recordingId = recording.id {
                AppLog.shared.backgroundProcessing("Recording already exists in Core Data")
                return recordingId
        }

        // Create recording entry if it doesn't exist
        AppLog.shared.backgroundProcessing("Creating recording entry in Core Data")

        // Get file metadata
        let fileSize = getFileSize(url: recordingURL)
        let duration = await getAudioDuration(url: recordingURL)

        return try await MainActor.run {
            let recordingId = try appCoordinator.addRecording(
                url: recordingURL,
                name: recordingName,
                date: Date(),
                fileSize: fileSize,
                duration: duration,
                quality: .whisperOptimized,
                locationData: nil
            )

            AppLog.shared.backgroundProcessing("Created recording entry with ID: \(recordingId)")
            return recordingId
        }
    }

    private func resolveRecordingID(for recordingURL: URL) throws -> UUID {
        let recordingId = try enhancedFileManager.getCoordinator()?.coreDataManager.fetchRecording(url: recordingURL)?.id
        return try requiredRecordingID(recordingId, for: recordingURL)
    }

    private func getFileSize(url: URL) -> Int64 {
        do {
            let resourceValues = try url.resourceValues(forKeys: [.fileSizeKey])
            return Int64(resourceValues.fileSize ?? 0)
        } catch {
            AppLog.shared.backgroundProcessing("Error getting file size: \(error.localizedDescription)", level: .error)
            return 0
        }
    }

    private func getAudioDuration(url: URL) async -> TimeInterval {
        do {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            return CMTimeGetSeconds(duration)
        } catch {
            AppLog.shared.backgroundProcessing("Error getting audio duration: \(error.localizedDescription)", level: .error)
            return 0
        }
    }

    private func saveTranscript(
        _ transcriptData: TranscriptData,
        speakerLabelWarning: LocalSpeakerLabelWarning?,
        cleanupWarning: TranscriptCleanupWarning? = nil
    ) throws {
        try Task.checkCancellation()
        let transcriptId = try persistBackgroundTranscript(
            transcriptData,
            using: enhancedFileManager.getCoordinator()
        )
        AppLog.shared.backgroundProcessing("Transcript saved to Core Data with ID: \(transcriptId)")
        AppLog.shared.backgroundProcessing("Saved transcript: \(transcriptData.segments.count) segments, \(transcriptData.fullText.count) characters", level: .debug)

        // Call completion handler if set
        if let completionHandler = onTranscriptionCompleted,
           let currentJob {
            completionHandler(transcriptData, currentJob, speakerLabelWarning, cleanupWarning)
        }
    }

    private func summarizationText(
        _ transcriptEntry: TranscriptEntry, recordingURL: URL, recordingName: String, recordingDate: Date
    ) throws -> String {
        let transcriptText: String
        if let segmentsJSON = transcriptEntry.segments,
           let segmentsData = segmentsJSON.data(using: .utf8),
           let segments = try? JSONDecoder().decode([TranscriptSegment].self, from: segmentsData) {
            // Parse speaker mappings if available
            var speakerMappings: [String: String] = [:]
            if let mappingsJSON = transcriptEntry.speakerMappings,
               let mappingsData = mappingsJSON.data(using: .utf8) {
                speakerMappings = (try? JSONDecoder().decode([String: String].self, from: mappingsData)) ?? [:]
            }
            // Build TranscriptData to use textForSummarization (includes speaker labels)
            var transcriptData = TranscriptData(
                recordingURL: recordingURL,
                recordingName: recordingName,
                recordingDate: recordingDate,
                segments: segments,
                speakerMappings: speakerMappings
            )
            transcriptData.selectedRepresentation = TranscriptRepresentation(storedValue: transcriptEntry.selectedRepresentation)
            transcriptText = transcriptData.textForSummarization
        } else {
            throw BackgroundProcessingError.processingFailed("Could not read transcript text for \(recordingName)")
        }

        return transcriptText
    }

    private func generateJobSummary(
        _ job: ProcessingJob, text transcriptText: String, recordingDate resolvedRecordingDate: Date
    ) async throws -> EnhancedSummaryData {
        // Generate summary using SummaryManager (same path as SummariesView)
        do {
            let access = continuedSummary?.access ?? MLXGPUAccess()
            let context = MLXSummaryJob(id: job.id, access: access) { [weak self] progress in
                guard let self, self.currentJob?.id == job.id else { return }
                self.continuedSummary?.report(progress)
                self.mlxProgress.value = progress
            }
            defer { mlxProgress.value = nil }
            return try await MLXSummaryJob.$current.withValue(context) {
                try await SummaryManager.shared.generateEnhancedSummary(
                    from: transcriptText,
                    for: job.recordingURL,
                    recordingName: job.recordingName,
                    recordingDate: resolvedRecordingDate,
                    engineName: job.type.engineName,
                    promptTemplate: job.summaryPromptTemplate,
                    queueOwnsBackgroundTask: backgroundTaskID != .invalid || continuedSummary?.running == true
                )
            }
        } catch {
            // If the task was cancelled but the error got wrapped, re-throw as CancellationError
            if Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    private func processSummarizationJob(_ job: ProcessingJob, engine: String) async throws {
        let diskWriteSignpost = DiskWriteSignposts.begin(.summarization)
        defer { DiskWriteSignposts.end(diskWriteSignpost) }
        AppLog.shared.backgroundProcessing("Starting summarization job")

        try Task.checkCancellation()

        // Update progress
        let progressJob = job.withProgress(0.1)
        try await updateJob(progressJob)

        // Look up the recording in Core Data to get IDs
        let recording = try coreDataManager.fetchRecording(url: job.recordingURL)
        guard let recordingId = recording?.id else {
            throw BackgroundProcessingError.processingFailed("Recording not found in Core Data for \(job.recordingName)")
        }

        // Get transcript data
        guard let transcriptEntry = try coreDataManager.fetchTranscript(for: recordingId),
              let transcriptId = transcriptEntry.id else {
            throw BackgroundProcessingError.processingFailed("No transcript found for \(job.recordingName). Transcribe the recording first.")
        }

        let resolvedRecordingDate = recording?.recordingDate ?? job.startTime

        let transcriptText = try summarizationText(
            transcriptEntry, recordingURL: job.recordingURL,
            recordingName: job.recordingName, recordingDate: resolvedRecordingDate
        )

        guard !transcriptText.isEmpty else {
            throw BackgroundProcessingError.processingFailed("Transcript is empty for \(job.recordingName)")
        }

        AppLog.shared.backgroundProcessing("Found transcript with \(transcriptText.count) characters", level: .debug)

        // Update progress after getting transcript
        let transcriptProgressJob = job.withProgress(0.3)
        try await updateJob(transcriptProgressJob)

        try Task.checkCancellation()

        let route = BackgroundSummarizationRoute(engineName: engine)
        let engineValidation = SummaryManager.shared.validateEngineAvailability(
            route == .ollama ? AIEngineType.localLLM.rawValue : engine
        )
        guard engineValidation.isValid, engineValidation.isAvailable else {
            throw BackgroundProcessingError.processingFailed(
                engineValidation.errorMessage ?? "Selected summarization engine is unavailable"
            )
        }

        if route == .ollama {
            let connection = await SummaryManager.shared.checkEngineAvailability(AIEngineType.localLLM.rawValue)
            guard connection.isAvailable else {
                throw BackgroundProcessingError.processingFailed(
                    connection.errorMessage ?? "Ollama server is unavailable"
                )
            }
        }

        let enhancedSummary = try await generateJobSummary(
            job, text: transcriptText, recordingDate: resolvedRecordingDate
        )
        try Task.checkCancellation()

        // Update progress after summarization
        try await updateJob(job.withProgress(0.8))
        try Task.checkCancellation()

        try continuedSummary?.access.check()
        // Save summary to Core Data using RecordingWorkflowManager
        let workflowManager = enhancedFileManager.getCoordinator()?.workflowManager
            ?? RecordingWorkflowManager(coreDataManager: coreDataManager)
        let summaryId = try workflowManager.createSummary(
            for: recordingId,
            transcriptId: transcriptId,
            summary: enhancedSummary.summary,
            tasks: enhancedSummary.tasks,
            reminders: enhancedSummary.reminders,
            titles: enhancedSummary.titles,
            contentType: enhancedSummary.contentType,
            aiEngine: enhancedSummary.aiEngine,
            aiModel: enhancedSummary.aiModel,
            promptTemplate: enhancedSummary.promptTemplate,
            originalLength: enhancedSummary.originalLength,
            processingTime: enhancedSummary.processingTime
        )

        guard summaryId != nil else {
            throw BackgroundProcessingError.processingFailed("Failed to save summary for \(job.recordingName)")
        }

        // Cleanup of an old regeneration row is part of the successful
        // replacement path; retain the mapping when the new save throws.
        regenerationSummaryIds.removeValue(forKey: job.id)

        AppLog.shared.backgroundProcessing("Summary saved with ID: \(summaryId?.uuidString ?? "nil")", level: .debug)

        // Update recording name if the AI generated a better one.
        //
        if enhancedSummary.recordingName != job.recordingName {
            AppLog.shared.backgroundProcessing("Updating recording name from AI-generated title", level: .debug)
            afterCommit(
                "Applying the AI-generated title to recording \(recordingId)",
                category: .backgroundProcessing
            ) {
                try coreDataManager.updateRecordingName(for: recordingId, newName: enhancedSummary.recordingName)
            }
        }

        // Update progress to near-complete (processNextJob sets final .completed status).
        //
        // Progress is bookkeeping and the summary above is already durable, so a
        // failed write here must not reach processNextJob: `outputCommitted` is
        // only set once this function returns, so the throw would take the plain
        // failure path and invite a retry that pays for the summary twice. The
        // terminal save still runs, and its own failure is handled there.
        let nearCompleteJob = job.withProgress(0.95)
        await afterCommit(
            "Recording near-complete progress for job \(job.id)",
            category: .backgroundProcessing
        ) {
            try await updateJob(nearCompleteJob)
        }

        AppLog.shared.backgroundProcessing("Summarization job completed")
    }

    private func performCleanupTasks(for job: ProcessingJob) async {
        AppLog.shared.backgroundProcessing("Performing cleanup tasks for job")

        // Clean up temporary chunk files
        if let chunks = job.chunks {
            try? await chunkingService.cleanupChunks(chunks)
        }

        // This post-commit cache update must not reinterpret a failed
        // recording read as an ordinary recording with no cloud eligibility.
        guard let coordinator = enhancedFileManager.getCoordinator() else {
            AppLog.shared.backgroundProcessing(
                "File relationship cleanup withheld because the app coordinator is unavailable",
                level: .error
            )
            return
        }
        do {
            guard let recording = try coordinator.coreDataManager.fetchRecording(url: job.recordingURL) else {
                throw BackgroundProcessingError.recordingIdentityUnavailable(job.recordingURL)
            }
            await enhancedFileManager.updateFileRelationships(
                for: job.recordingURL,
                relationships: FileRelationships(
                    recordingURL: job.recordingURL,
                    recordingName: job.recordingName,
                    recordingDate: recording.recordingDate ?? job.startTime,
                    transcriptExists: true,
                    summaryExists: false,
                    iCloudSyncEligible: SummaryManager.shared.getiCloudManager().isEnabled
                        && !recording.isCloudSyncDisabled
                )
            )
        } catch {
            AppLog.shared.backgroundProcessing(
                "File relationship cleanup withheld because recording lookup failed: \(error.localizedDescription)",
                level: .error
            )
        }
    }

    private func cleanupSourceAudio(for job: ProcessingJob) {
        guard let sourcePath = job.sourceAudioPath, sourcePath.hasPrefix("cleaned_") else { return }
        let sourceURL = job.audioSourceURL
        guard FileManager.default.fileExists(atPath: sourceURL.path) else { return }

        do {
            try FileManager.default.removeItem(at: sourceURL)
            AppLog.shared.backgroundProcessing("Cleaned up source audio file after durable job completion")
        } catch {
            AppLog.shared.backgroundProcessing(
                "Could not remove source audio file after durable job completion: \(error.localizedDescription)",
                level: .error
            )
        }
    }

    private func updateFileMetadata(for job: ProcessingJob) async {
        AppLog.shared.backgroundProcessing("Updating file metadata for job")

        guard let coordinator = enhancedFileManager.getCoordinator() else {
            AppLog.shared.backgroundProcessing(
                "File relationship update withheld because the app coordinator is unavailable",
                level: .error
            )
            return
        }

        do {
            // This post-commit cache update must not reinterpret a failed
            // recording read as an ordinary recording with no cloud eligibility.
            guard let recording = try coordinator.coreDataManager.fetchRecording(url: job.recordingURL) else {
                throw BackgroundProcessingError.recordingIdentityUnavailable(job.recordingURL)
            }
            await enhancedFileManager.updateFileRelationships(
                for: job.recordingURL,
                relationships: FileRelationships(
                    recordingURL: job.recordingURL,
                    recordingName: job.recordingName,
                    recordingDate: recording.recordingDate ?? job.startTime,
                    transcriptExists: true,
                    summaryExists: false,
                    iCloudSyncEligible: SummaryManager.shared.getiCloudManager().isEnabled
                        && !recording.isCloudSyncDisabled
                )
            )
        } catch {
            AppLog.shared.backgroundProcessing(
                "File relationship update withheld because recording lookup failed: \(error.localizedDescription)",
                level: .error
            )
        }
    }

    // MARK: - Job Status Management

    private func saveErrorLog(for job: ProcessingJob, error: Error) async {
        let errorLog = """
        =================
        JOB ERROR LOG
        =================
        Date: \(Date())
        Job ID: \(job.id)
        Job Type: \(job.type.displayName)
        Recording: \(job.recordingName)
        Recording URL: \(job.recordingURL)
        File Exists: \(FileManager.default.fileExists(atPath: job.recordingURL.path))

        ERROR DETAILS:
        - Type: \(type(of: error))
        - Description: \(error.localizedDescription)
        - Full Error: \(error)

        SYSTEM INFO:
        - Battery Level: \(Self.batteryLevelString)
        - Battery State: \(Self.batteryStateString)
        - Available Memory: \(ProcessInfo.processInfo.physicalMemory)

        =================
        """

        AppLog.shared.backgroundProcessing("Saving error log for job: \(job.id)", level: .error)

        // Also log to the enhanced logger
        EnhancedLogger.shared.logBackgroundProcessing("Detailed error log:\n\(errorLog)", level: .error)
    }

    private func handleJobFailure(_ job: ProcessingJob, error: Error) async {
        AppLog.shared.backgroundProcessing("Handling job failure: \(error.localizedDescription)", level: .error)

        // Log the error for debugging
        EnhancedLogger.shared.logBackgroundProcessing("Job failed: \(error.localizedDescription)", level: .error)

        // Attempt recovery based on error type
        if let processingError = error as? AudioProcessingError {
            switch processingError {
            case .chunkingFailed:
                // Try processing without chunking
                AppLog.shared.backgroundProcessing("Attempting to process without chunking", level: .error)
                // Implementation would go here
            case .backgroundProcessingFailed:
                // Queue for retry when app returns to foreground
                AppLog.shared.backgroundProcessing("Queuing job for retry", level: .error)
                // Implementation would go here
            default:
                AppLog.shared.backgroundProcessing("No specific recovery strategy for this error", level: .error)
            }
        }
    }

    // MARK: - App Lifecycle Management

    private func setupAppLifecycleObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: PlatformLifecycle.didEnterBackgroundNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: PlatformLifecycle.willEnterForegroundNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillTerminate),
            name: PlatformLifecycle.willTerminateNotification,
            object: nil
        )
    }

    @objc private func appDidEnterBackground() {
        // Capture the current attempt before asynchronous cleanup or a quick return.
        continuedSummary?.enteredBackground = true
        AppLog.shared.backgroundProcessing("App entered background")
        Task { @MainActor in
            await handleAppBackgrounding()
        }
    }

    @objc private func appWillEnterForeground() {
        AppLog.shared.backgroundProcessing("App will enter foreground")
        Task { @MainActor in
            await handleAppForegrounding()
        }
    }

    @objc private func appWillTerminate() {
        AppLog.shared.backgroundProcessing("App will terminate")
        Task { @MainActor in
            await handleAppTermination()
        }
    }

    private func handleAppBackgrounding() async {
        AppLog.shared.backgroundProcessing("Handling app backgrounding")

        #if os(iOS)
        if currentJob?.usesLocalGPU == true {
            let granted = continuedSummary?.running == true
            AppLog.shared.backgroundProcessing("[MLX] Background transition. GPU grant: \(granted)")
            return
        }
        #endif
        // If there's an active job, ensure background task is running
        if currentJob != nil {
            if backgroundTaskID == .invalid {
                await beginBackgroundTask()
            } else {
                await enableBackgroundAudioKeepAliveIfNeeded()
            }
        }

        // Schedule background processing task if there are queued jobs
        await scheduleBackgroundProcessingIfNeeded()

        // Send a detailed notification about ongoing processing
        if let job = currentJob {
            let jobTypeDesc = switch job.type {
            case .transcription: "Transcription"
            case .summarization: "Summarization"
            }
            let modelInfo = job.modelName.map { " (\($0))" } ?? ""
            let queuedCount = activeJobs.filter { $0.status == .queued }.count
            let queueInfo = queuedCount > 0 ? " + \(queuedCount) queued" : ""

            await sendNotification(
                title: "\(jobTypeDesc) in Background",
                body: "\(job.recordingName) — \(job.type.engineName)\(modelInfo)\(queueInfo)"
            )
        } else if !activeJobs.filter({ $0.status == .queued }).isEmpty {
            let queuedCount = activeJobs.filter { $0.status == .queued }.count
            await sendNotification(
                title: "Jobs Queued",
                body: "\(queuedCount) job\(queuedCount == 1 ? "" : "s") will continue when you return to the app."
            )
        }
    }

    /// Schedule background processing task for queued jobs
    private func scheduleBackgroundProcessingIfNeeded() async {
        #if os(iOS)
        guard !activeJobs.filter({ $0.status == .queued }).isEmpty else { return }

        let request = BGProcessingTaskRequest(identifier: "com.bisonai.audio-processing")
        request.requiresNetworkConnectivity = true // For cloud-based transcription services
        request.requiresExternalPower = false // Can run on battery
        request.earliestBeginDate = Date(timeIntervalSinceNow: 10) // Start in 10 seconds

        do {
            try BGTaskScheduler.shared.submit(request)
            AppLog.shared.backgroundProcessing("Scheduled background processing task for queued jobs")
        } catch {
            AppLog.shared.backgroundProcessing("Failed to schedule background processing: \(error.localizedDescription)", level: .error)
        }
        #endif
        // macOS: jobs keep running in-process; no scheduler needed.
    }

    private func handleAppForegrounding() async {
        AppLog.shared.backgroundProcessing("Handling app foregrounding")

        await disableBackgroundAudioKeepAliveIfNeeded()

        // Clear notification badge
        await clearNotificationBadge()

        // Check if any jobs completed while in background
        await checkForCompletedJobs()

        // Resume processing of any interrupted jobs (with engine availability checks)
        await resumeInterruptedJobs()

        // Post notification for other components to check for unprocessed recordings
        NotificationCenter.default.post(name: NSNotification.Name("CheckForUnprocessedRecordings"), object: nil)

        // Resume processing if needed (interrupted jobs that were re-queued + existing queued jobs)
        if currentJob == nil && !activeJobs.filter({ $0.status == .queued }).isEmpty {
            AppLog.shared.backgroundProcessing("Resuming queued background processing jobs")
            await processNextJob()
        }
    }

    /// Resume jobs that were interrupted due to background limitations
    private func resumeInterruptedJobs(notify: Bool = true) async {
        // Find interrupted jobs (using the new .interrupted status)
        let interruptedJobs = activeJobs.filter {
            $0.status.isInterrupted && !crashProtectedJobIDs.contains($0.id) && !isRecoveryJob($0.id)
        }

        // Also find legacy interrupted jobs (from old .failed status messages)
        let legacyInterruptedJobs = activeJobs.filter { job in
            guard !crashProtectedJobIDs.contains(job.id), !isRecoveryJob(job.id) else { return false }
            if case .failed(let message) = job.status {
                return message.contains("interrupted") || message.contains("App was terminated") || message.contains("App was closed")
            }
            return false
        }

        let allInterrupted = interruptedJobs + legacyInterruptedJobs

        guard !allInterrupted.isEmpty else { return }

        AppLog.shared.backgroundProcessing("Found \(allInterrupted.count) interrupted jobs to resume")

        // Deduplicate by recording path
        var seenRecordings: Set<String> = []
        var jobsToResume: [ProcessingJob] = []
        var jobsToRemove: [ProcessingJob] = []

        for job in allInterrupted {
            if !seenRecordings.contains(job.recordingPath) {
                seenRecordings.insert(job.recordingPath)
                jobsToResume.append(job)
            } else {
                jobsToRemove.append(job)
                AppLog.shared.backgroundProcessing("Removing duplicate interrupted job: \(job.type.displayName)")
            }
        }

        // Remove duplicate jobs
        for job in jobsToRemove {
            do {
                if let jobEntry = try coreDataManager.fetchProcessingJob(id: job.id) {
                    try coreDataManager.deleteProcessingJob(jobEntry)
                }
                MLXSummaryJob.clear(job.id)
                activeJobs.removeAll { $0.id == job.id }
            } catch {
                jobLoadError = "Duplicate processing jobs could not be reconciled: \(error.localizedDescription)"
                AppLog.shared.backgroundProcessing(
                    "Could not delete duplicate interrupted job \(job.id): \(error.localizedDescription)",
                    level: .error
                )
            }
        }

        // Check engine availability and resume each job
        var resumedCount = 0
        var waitingCount = 0

        for job in jobsToResume {
            let availability = await checkEngineAvailability(for: job.type)

            if availability.available {
                let resumedJob = job.withStatus(.queued).withProgress(0.0)
                do {
                    try await updateJob(resumedJob)
                    resumedCount += 1
                    AppLog.shared.backgroundProcessing("Resumed job: \(job.type.displayName)")
                } catch {
                    jobLoadError = "Interrupted jobs could not be resumed: \(error.localizedDescription)"
                    AppLog.shared.backgroundProcessing(
                        "Could not persist resumed job state: \(error.localizedDescription)",
                        level: .error
                    )
                }
            } else {
                // Keep as interrupted with updated reason
                let reason = availability.reason ?? "Engine unavailable"
                let waitingJob = job.withStatus(.interrupted(reason))
                do {
                    try await updateJob(waitingJob)
                    waitingCount += 1
                    AppLog.shared.backgroundProcessing("Job waiting: \(job.type.displayName) — \(reason)")
                } catch {
                    jobLoadError = "Interrupted jobs could not be retained: \(error.localizedDescription)"
                    AppLog.shared.backgroundProcessing(
                        "Could not persist waiting job state: \(error.localizedDescription)",
                        level: .error
                    )
                }
            }
        }

        if notify && resumedCount > 0 {
            await sendNotification(
                title: "Jobs Resumed",
                body: "Resumed \(resumedCount) interrupted job\(resumedCount == 1 ? "" : "s")."
            )
        }
        if notify && waitingCount > 0 {
            await sendNotification(
                title: "Jobs Waiting",
                body: "\(waitingCount) job\(waitingCount == 1 ? "" : "s") waiting for engine availability."
            )
        }

        if jobsToRemove.count > 0 {
            AppLog.shared.backgroundProcessing("Cleaned up \(jobsToRemove.count) duplicate interrupted jobs")
        }
    }

    // MARK: - Engine Availability Checking

    private func checkEngineAvailability(for jobType: JobType) async -> (available: Bool, reason: String?) {
        switch jobType {
        case .transcription(let engine):
            return await checkTranscriptionEngineAvailability(engine)
        case .summarization(let engine):
            return await checkSummarizationEngineAvailability(engine)
        }
    }

    private func checkTranscriptionEngineAvailability(_ engine: TranscriptionEngine) async -> (available: Bool, reason: String?) {
        switch engine {
        case .fluidAudio:
            guard engine.isAvailable else {
                return (false, "On-device transcription is not supported on this device or build")
            }
            guard FluidAudioManager.shared.isModelReady else {
                return (false, "On-device transcription model is not downloaded")
            }
            return (true, nil)
        case .mistralAI:
            // Cloud engines need network
            return await checkNetworkAvailability(engineName: engine.rawValue)
        case .whisper:
            // Local server needs connectivity check
            return await checkLocalServerAvailability(engineName: "Whisper Local Server")
        case .notConfigured:
            return (false, "No transcription engine configured")
        }
    }

    private func checkSummarizationEngineAvailability(_ engine: String) async -> (available: Bool, reason: String?) {
        let lowerEngine = engine.lowercased()

        // On-device engines
        if lowerEngine.contains("mlx") || lowerEngine.contains("apple intelligence") ||
           lowerEngine.contains("apple native") || lowerEngine.contains("foundation") {
            return (true, nil)
        }

        // Local server engines
        if lowerEngine.contains("ollama") || lowerEngine.contains("local") {
            return await checkLocalServerAvailability(engineName: engine)
        }

        // Cloud engines (Google AI, Mistral, or a compatible API)
        return await checkNetworkAvailability(engineName: engine)
    }

    private func checkNetworkAvailability(engineName: String) async -> (available: Bool, reason: String?) {
        // Simple reachability check using URLSession
        let url = URL(string: "https://www.apple.com/library/test/success.html")!
        var request = URLRequest(url: url)
        request.timeoutInterval = 5

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                return (true, nil)
            }
            return (false, "\(engineName) requires network. Check your connection.")
        } catch {
            return (false, "\(engineName) requires network. Check your connection.")
        }
    }

    private func checkLocalServerAvailability(engineName: String) async -> (available: Bool, reason: String?) {
        // For local servers, we check if the default port is reachable
        // Ollama default: localhost:11434
        // Whisper local: configured port
        let ollamaURL = URL(string: "http://localhost:11434/api/tags")!
        var request = URLRequest(url: ollamaURL)
        request.timeoutInterval = 3

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) {
                return (true, nil)
            }
            return (false, "\(engineName) server is not available. Start the server and reopen the app.")
        } catch {
            return (false, "\(engineName) server is not available. Start the server and reopen the app.")
        }
    }

    private func handleAppTermination() async {
        AppLog.shared.backgroundProcessing("Handling app termination")

        // Set reason so the Task's CancellationError catch uses .interrupted instead of .cancelled
        cancellationReason = "App was closed"
        currentTaskHandle?.cancel()

        // Note: For termination, the Task may not get a chance to run its catch block,
        // so also directly mark the job as interrupted as a safety net
        if let job = currentJob {
            let interruptedJob = job.withStatus(.interrupted("App was closed"))
            do {
                try await updateJob(interruptedJob)

                let jobTypeDesc = switch job.type {
                case .transcription: "Transcription"
                case .summarization: "Summarization"
                }
                let modelInfo = job.modelName.map { " (\($0))" } ?? ""
                await sendNotification(
                    title: "\(jobTypeDesc) Stopped",
                    // Do not promise resumption. A persisted "Interrupted" job is
                    // quarantined on the next cold load, because no durable
                    // attempt-to-output receipt proves the previous attempt did not
                    // already commit output. It comes back as a recovery issue for
                    // review, never as an automatic replay.
                    body: "\(job.recordingName) — \(job.type.engineName)\(modelInfo) was stopped because the app was closed. Open the app and check Background Processing to review it."
                )
            } catch {
                jobLoadError = "The interrupted job state could not be saved before termination."
                AppLog.shared.backgroundProcessing(
                    "Could not persist termination state: \(error.localizedDescription)",
                    level: .error
                )
            }
        }

        currentJob = nil
        cancellationReason = nil
        await endBackgroundTask()
    }

    private func checkForCompletedJobs() async {
        // Check for stale jobs that may have been abandoned
        await cleanupStaleJobs()

        // External cloud jobs are represented by local job records while processing.
        // For now, we mainly focus on cleaning up stale local jobs
        AppLog.shared.backgroundProcessing("Checked for completed and stale background jobs", level: .debug)
    }

    // MARK: - Core Data Persistence

    private func loadJobsFromCoreData() throws {
        let jobEntries = try coreDataManager.getAllProcessingJobs()
        var restoredJobs: [ProcessingJob] = []
        var restoredIssues: [JobRecoveryIssue] = []
        var quarantineFailures: [String] = []

        for jobEntry in jobEntries {
            // Read durable quarantine before validating fields which may still be
            // missing. Reopening must not overwrite the original status evidence.
            if jobEntry.status == "Failed", let marker = JobRecoveryMarker.decode(jobEntry.error) {
                restoredIssues.append(JobRecoveryIssue(
                    jobID: jobEntry.id, recordingName: jobEntry.recordingName,
                    rawStatus: marker.rawStatus, message: marker.reason, isDurablyQuarantined: true
                ))
                if requiredJobFieldFailure(for: jobEntry) == nil,
                   let job = convertToProcessingJob(from: jobEntry, status: .failed(marker.reason)) {
                    restoredJobs.append(job)
                }
                continue
            }
            // No durable attempt-to-output receipt exists yet. A prior worker
            // may have committed output before its terminal job save. Withhold
            // automatic replay rather than repeat a provider request or overwrite it.
            if jobEntry.status == "Processing" || jobEntry.status == "Interrupted" {
                let reason = "The previous processing attempt ended without a verified completion. "
                    + "Review retained output before starting a new attempt."
                appendRecovery(
                    for: jobEntry,
                    cause: jobEntry.status == "Processing" ? .processing : .interrupted,
                    reason: reason,
                    restoredJobs: &restoredJobs,
                    restoredIssues: &restoredIssues, quarantineFailures: &quarantineFailures
                )
                continue
            }
            if let requiredFieldFailure = requiredJobFieldFailure(for: jobEntry) {
                appendRecovery(
                    for: jobEntry,
                    cause: .invalidFields,
                    reason: JobRecoveryIssueMessage.invalidJob(requiredFieldFailure),
                    restoredJobs: &restoredJobs,
                    restoredIssues: &restoredIssues,
                    quarantineFailures: &quarantineFailures
                )
                continue
            }

            switch PersistedJobStatusDecoder.decode(jobEntry.status) {
            case .supported(let decodedStatus):
                if case .failed = decodedStatus,
                   jobEntry.error?.hasPrefix(JobRecoveryMarker.prefix) == true {
                    let reason = JobRecoveryIssueMessage.invalidJob("the persisted recovery marker is corrupt")
                    appendRecovery(
                        for: jobEntry,
                        cause: .corruptMarker,
                        reason: reason,
                        restoredJobs: &restoredJobs,
                        restoredIssues: &restoredIssues,
                        quarantineFailures: &quarantineFailures
                    )
                } else if let job = convertToProcessingJob(
                    from: jobEntry,
                    status: restoredStatus(decodedStatus, error: jobEntry.error)
                ) {
                    restoredJobs.append(job)
                } else {
                    appendRecovery(
                        for: jobEntry,
                        cause: .restorationFailed,
                        reason: JobRecoveryIssueMessage.invalidJob("one or more required fields could not be restored"),
                        restoredJobs: &restoredJobs,
                        restoredIssues: &restoredIssues,
                        quarantineFailures: &quarantineFailures
                    )
                }
            case .unsupported(let rawStatus):
                let reason = JobRecoveryIssueMessage.unsupportedStatus(rawStatus)
                appendRecovery(
                    for: jobEntry,
                    cause: .unsupportedStatus,
                    reason: reason,
                    restoredJobs: &restoredJobs,
                    restoredIssues: &restoredIssues,
                    quarantineFailures: &quarantineFailures
                )
            }
        }

        activeJobs = restoredJobs
        recoveryIssues = restoredIssues

        if !quarantineFailures.isEmpty {
            jobLoadError = "Some processing jobs could not be quarantined safely; processing is withheld: "
                + quarantineFailures.joined(separator: "; ")
        }
    }

    // Only log known categories. Persisted statuses can contain arbitrary text.
    private enum RecoveryCause: String {
        case processing, interrupted, invalidFields, corruptMarker, restorationFailed, unsupportedStatus
    }

    private func appendRecovery(
        for jobEntry: ProcessingJobEntry,
        cause: RecoveryCause,
        reason: String,
        restoredJobs: inout [ProcessingJob],
        restoredIssues: inout [JobRecoveryIssue],
        quarantineFailures: inout [String]
    ) {
        let issueID = jobEntry.id
        let rawStatus = jobEntry.status
        let event = "job_quarantined id=\(issueID?.uuidString ?? "without identity")"
        do {
            try coreDataManager.quarantineProcessingJob(
                jobEntry,
                rawStatus: rawStatus,
                reason: reason
            )
            AppLog.shared.backgroundProcessing(
                "\(event) outcome=durable reason=\(cause.rawValue)",
                level: .error
            )
            restoredIssues.append(JobRecoveryIssue(
                jobID: issueID,
                recordingName: jobEntry.recordingName,
                rawStatus: rawStatus,
                message: reason,
                isDurablyQuarantined: true
            ))
            if let job = convertToProcessingJob(from: jobEntry, status: .failed(reason)) {
                restoredJobs.append(job)
            }
        } catch {
            restoredIssues.append(JobRecoveryIssue(
                jobID: issueID,
                recordingName: jobEntry.recordingName,
                rawStatus: rawStatus,
                message: reason + " The quarantine save failed and the row was retained for retry.",
                isDurablyQuarantined: false
            ))
            quarantineFailures.append(
                "job \(issueID?.uuidString ?? "without identity"): \(error.localizedDescription)"
            )
            AppLog.shared.backgroundProcessing(
                "\(event) outcome=failed reason=\(cause.rawValue) "
                    + "errorDomain=\((error as NSError).domain) errorCode=\((error as NSError).code)",
                level: .error
            )
        }
    }

    private func requiredJobFieldFailure(for jobEntry: ProcessingJobEntry) -> String? {
        guard jobEntry.id != nil else { return "the job has no identifier" }
        guard let recordingURL = jobEntry.recordingURL,
              !recordingURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "the recording path is missing"
        }
        guard let recordingName = jobEntry.recordingName,
              !recordingName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "the recording name is missing"
        }
        guard let jobType = jobEntry.jobType,
              !jobType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "the job type is missing"
        }
        guard jobEntry.startTime != nil else { return "the start time is missing" }
        guard let engine = jobEntry.engine,
              !engine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "the processing engine is missing"
        }

        if jobType.hasPrefix("Transcription"), TranscriptionEngine(rawValue: engine) == nil {
            return "the transcription engine is unsupported"
        }
        guard jobType.hasPrefix("Transcription") || jobType.hasPrefix("Summarization") else {
            return "the job type is unsupported"
        }
        return nil
    }

    private func restoredStatus(
        _ decodedStatus: JobProcessingStatus,
        error: String?
    ) -> JobProcessingStatus {
        switch decodedStatus {
        case .processing:
            // A persisted processing row has no live task after a relaunch.
            return .interrupted(error ?? "Recovered after app restart")
        case .failed:
            return .failed(error ?? "Unknown error")
        case .interrupted:
            return .interrupted(error ?? "App was closed")
        default:
            return decodedStatus
        }
    }

    private func convertToProcessingJob(
        from jobEntry: ProcessingJobEntry,
        status: JobProcessingStatus
    ) -> ProcessingJob? {
        guard let id = jobEntry.id,
              let recordingPath = jobEntry.recordingURL,
              let recordingName = jobEntry.recordingName,
              let jobType = jobEntry.jobType,
              let engineValue = jobEntry.engine,
              let startTime = jobEntry.startTime else {
            return nil
        }

        // Convert job type string back to JobType enum
        let type: JobType
        if jobType.hasPrefix("Transcription"),
           let engine = TranscriptionEngine(rawValue: engineValue) {
            type = .transcription(engine: engine)
        } else if jobType.hasPrefix("Summarization") {
            let persistedEngine = engineValue
            let normalizedEngine = persistedEngine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let validEngineNames = Set(AIEngineType.allCases.map(\.rawValue))
            // A queued OpenAI job has a successor: startup migrates that provider's
            // key and selection to Compatible API, so send the job there rather than
            // to an unrelated engine that may have no model or key configured.
            let legacyOpenAINames = ["openai", "gpt-4", "gpt-3.5"]
            let engine: String
            if legacyOpenAINames.contains(normalizedEngine),
               UserDefaults.standard.bool(forKey: "enableOpenAICompatible") {
                engine = AIEngineType.openAICompatible.rawValue
            } else if legacyOpenAINames.contains(normalizedEngine) || !validEngineNames.contains(persistedEngine) {
                engine = DeviceCapabilities.supportsMLX
                    ? AIEngineType.mlxSwift.rawValue
                    : AIEngineType.mistralAI.rawValue
            } else {
                engine = persistedEngine
            }
            type = .summarization(engine: engine)
        } else {
            return nil
        }

        let restoredValues = ProcessingJob.restoredPersistenceValues(from: jobEntry.modelName)
        return ProcessingJob(
            id: id,
            type: type,
            recordingPath: recordingPath,
            recordingName: recordingName,
            modelName: restoredValues.modelName,
            status: status,
            progress: jobEntry.progress,
            startTime: startTime,
            completionTime: jobEntry.completionTime,
            chunks: nil,
            error: jobEntry.error,
            localSpeakerLabelsConfiguration: restoredValues.configuration,
            transcriptCleanupEnabled: restoredValues.transcriptCleanupEnabled,
            summaryPromptTemplate: restoredValues.summaryPromptTemplate
        )
    }

    // MARK: - Keep Alive Audio

    private func startKeepAliveAudio() {
        guard keepAlivePlayer == nil else { return }

        AppLog.shared.backgroundProcessing("Starting keep-alive silent audio")
        do {
            // Create a temporary silent WAV file
            let tempDir = FileManager.default.temporaryDirectory
            let fileURL = tempDir.appendingPathComponent("keep_alive_silence.wav")

            if !FileManager.default.fileExists(atPath: fileURL.path) {
                // Create a 1-second silent buffer: 44.1kHz, 16-bit, mono
                let sampleRate = 44100.0
                let duration = 1.0
                let frameCount = Int(sampleRate * duration)

                guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
                      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else {
                    AppLog.shared.backgroundProcessing("Failed to create audio buffer for keep-alive", level: .error)
                    return
                }

                buffer.frameLength = AVAudioFrameCount(frameCount)
                // Buffer is initialized with zeros (silence) by default

                let audioFile = try AVAudioFile(forWriting: fileURL, settings: format.settings)
                try audioFile.write(from: buffer)
            }

            // Configure player
            keepAlivePlayer = try AVAudioPlayer(contentsOf: fileURL)
            keepAlivePlayer?.numberOfLoops = -1 // Infinite loop
            keepAlivePlayer?.volume = 0.0 // Silence
            keepAlivePlayer?.prepareToPlay()

            // Ensure audio session is active before playing
            // (Handled by configureBackgroundRecording, but safe to verify/retry if needed? No, rely on existing flow)

            if keepAlivePlayer?.play() == true {
                AppLog.shared.backgroundProcessing("Keep-alive audio started")
            } else {
                AppLog.shared.backgroundProcessing("Keep-alive audio failed to start playing", level: .error)
            }
        } catch {
            AppLog.shared.backgroundProcessing("Failed to start keep-alive audio: \(error.localizedDescription)", level: .error)
        }
    }

    private func stopKeepAliveAudio() {
        if keepAlivePlayer != nil {
            AppLog.shared.backgroundProcessing("Stopping keep-alive silent audio")
            keepAlivePlayer?.stop()
            keepAlivePlayer = nil
        }
    }

    private func enableBackgroundAudioKeepAliveIfNeeded() async {
        #if os(macOS)
        return
        #else
        guard currentJob?.usesLocalGPU != true else { return }
        guard !PlatformApp.isActive else {
            AppLog.shared.backgroundProcessing("Skipping keep-alive audio while app is active", level: .debug)
            return
        }

        guard !backgroundAudioKeepAliveActive else { return }

        // This manager shares EnhancedAudioSessionManager.shared with the
        // recorder. Reconfiguring it while a recording owns it discards the
        // configuration that recovery's activatePreparedSession() requires,
        // which surfaces as a bogus activation failure that stops the recording.
        guard !audioSessionManager.isOwnedByRecording else {
            AppLog.shared.backgroundProcessing(
                "Recording owns the shared audio session; skipping keep-alive audio",
                level: .debug
            )
            return
        }

        do {
            try await audioSessionManager.configureBackgroundProcessingSession()

            // Wait a moment for the audio session to be fully configured.
            try await Task.sleep(nanoseconds: 100_000_000)

            // A recording may have taken ownership while the keep-alive
            // configuration settled. Do not publish or start keep-alive audio
            // after that handoff; this check and the following synchronous
            // state/player setup are one MainActor turn.
            guard !audioSessionManager.isOwnedByRecording else {
                AppLog.shared.backgroundProcessing(
                    "Recording took ownership while keep-alive audio settled; skipping keep-alive start",
                    level: .debug
                )
                return
            }

            backgroundAudioKeepAliveActive = true
            AppLog.shared.backgroundProcessing("Playback audio session configured for background processing")

            let backgroundTime = PlatformBackgroundTask.remainingTime
            if backgroundTime != Double.greatestFiniteMagnitude {
                AppLog.shared.backgroundProcessing("After audio session config: \(Int(backgroundTime))s background time", level: .debug)
            } else {
                AppLog.shared.backgroundProcessing("After audio session config: Unlimited background time", level: .debug)
            }

            startKeepAliveAudio()
        } catch is AudioSessionTransitionError {
            AppLog.shared.backgroundProcessing(
                "Keep-alive audio was superseded by a newer audio-session transition",
                level: .debug
            )
        } catch {
            AppLog.shared.backgroundProcessing("CRITICAL: Could not configure background audio session: \(error.localizedDescription). This will severely limit background processing time.", level: .error)
        }
        #endif
    }

    private func disableBackgroundAudioKeepAliveIfNeeded() async {
        #if os(macOS)
        return
        #else
        guard backgroundAudioKeepAliveActive || keepAlivePlayer != nil else { return }

        stopKeepAliveAudio()
        backgroundAudioKeepAliveActive = false

        // If a recording took the shared session over while keep-alive was
        // running, tearing it down here would clear the configuration out from
        // under the recorder's recovery. Release only the keep-alive player.
        guard !audioSessionManager.isOwnedByRecording else {
            AppLog.shared.backgroundProcessing(
                "Recording owns the shared audio session; leaving it active",
                level: .debug
            )
            return
        }

        do {
            try await audioSessionManager.deactivateSession()
            AppLog.shared.backgroundProcessing("Audio session deactivated after background keep-alive")
        } catch {
            AppLog.shared.backgroundProcessing("Could not deactivate audio session: \(error.localizedDescription)", level: .error)
        }
        #endif
    }

    // MARK: - Background Task Management

    private var processingActivityName: String { currentJob?.activityName ?? "AudioProcessing-JobQueue" }

    private func beginBackgroundTask() async {
        #if os(macOS)
        beginMacProcessingActivity()
        #else
        // Don't start a new background task if one is already running
        guard backgroundTaskID == .invalid else {
            AppLog.shared.backgroundProcessing("Background task already running: \(backgroundTaskID.rawValue)", level: .debug)
            return
        }

        backgroundTaskID = PlatformBackgroundTask.begin(name: processingActivityName) { [weak self] in
            AppLog.shared.backgroundProcessing("Background task is about to expire", level: .error)
            Task { @MainActor in
                await self?.handleBackgroundTaskExpiration()
            }
        }

        if backgroundTaskID == .invalid {
            AppLog.shared.backgroundProcessing("Failed to start background task. Check background modes, device resources, or Background App Refresh setting.", level: .error)
            backgroundTaskStartTime = nil
        } else {
            // Record when this background task started
            backgroundTaskStartTime = Date()
            AppLog.shared.backgroundProcessing("Started background task: \(backgroundTaskID.rawValue)")

            // Check remaining background time immediately
            let remainingTime = PlatformBackgroundTask.remainingTime
            if remainingTime == Double.greatestFiniteMagnitude {
                AppLog.shared.backgroundProcessing("Background time: Unlimited (likely in foreground or audio session active)", level: .debug)
            } else {
                AppLog.shared.backgroundProcessing("Background time remaining: \(Int(remainingTime))s", level: .debug)

                // Diagnose potential issues
                if remainingTime < 30 {
                    AppLog.shared.backgroundProcessing("CRITICAL: Very limited background time (\(Int(remainingTime))s). Check Background App Refresh, Low Power Mode.", level: .error)
                } else if remainingTime < 300 {
                    AppLog.shared.backgroundProcessing("Limited background time (\(Int(remainingTime))s). Audio session may not be properly configured.", level: .error)
                }
            }

            // Start monitoring background time for long operations
            startBackgroundTimeMonitoring()

            // Start keep-alive audio only when actually backgrounded. Foreground
            // processing should not claim or reroute system audio.
            await enableBackgroundAudioKeepAliveIfNeeded()
        }
        #endif
    }

    #if os(macOS)
    private func beginMacProcessingActivity() {
        guard backgroundTaskID == .invalid else {
            AppLog.shared.backgroundProcessing(
                "macOS processing activity already running: \(backgroundTaskID.rawValue)",
                level: .debug
            )
            return
        }

        backgroundTaskID = PlatformBackgroundTask.begin(name: processingActivityName)
        backgroundTaskStartTime = Date()
        AppLog.shared.backgroundProcessing(
            "Started macOS processing activity: \(backgroundTaskID.rawValue)",
            level: .debug
        )
    }
    #endif

    private func endBackgroundTask() async {
        #if os(macOS)
        guard backgroundTaskID != .invalid else { return }
        AppLog.shared.backgroundProcessing(
            "Ending macOS processing activity: \(backgroundTaskID.rawValue)",
            level: .debug
        )
        PlatformBackgroundTask.end(backgroundTaskID)
        backgroundTaskID = .invalid
        backgroundTaskStartTime = nil
        #else
        await disableBackgroundAudioKeepAliveIfNeeded()

        // Cancel background time monitor first
        backgroundTimeMonitor?.cancel()
        backgroundTimeMonitor = nil

        if backgroundTaskID != .invalid {
            AppLog.shared.backgroundProcessing("Ending background task: \(backgroundTaskID.rawValue)")
            PlatformBackgroundTask.end(backgroundTaskID)
            backgroundTaskID = .invalid
            backgroundTaskStartTime = nil

            AppLog.shared.backgroundProcessing("Background task ended")
        }
        #endif
    }

    private func handleBackgroundTaskExpiration() async {
        AppLog.shared.backgroundProcessing("Background task is expiring, attempting graceful shutdown", level: .error)

        if currentJob?.usesLocalGPU == true {
            if let continuedSummary, !continuedSummary.running {
                continuedSummary.access.stop(.foregroundRequired)
            }
            await endBackgroundTask()
            return
        }
        // Set reason so the Task's CancellationError catch uses .interrupted instead of .cancelled
        cancellationReason = "App went to background"
        currentTaskHandle?.cancel()

        AppLog.shared.backgroundProcessing("Background task expiration handled — Task catch block will complete cleanup")
    }

    private func monitorBackgroundTime() {
        guard backgroundTaskID != .invalid else { return }

        let remainingTime = PlatformBackgroundTask.remainingTime

        // Skip monitoring and refreshing if we have unlimited time (app is likely in foreground or has special privileges/audio session active)
        guard remainingTime != Double.greatestFiniteMagnitude else { return }

        // Check if background task has been running too long (>25 seconds)
        // iOS warns if tasks are open for >30 seconds, so we refresh at 25s
        if let startTime = backgroundTaskStartTime {
            let taskAge = Date().timeIntervalSince(startTime)
            if taskAge > 25 {
                AppLog.shared.backgroundProcessing("Background task age: \(Int(taskAge))s - refreshing to avoid iOS warning", level: .debug)
                Task { @MainActor in
                    await self.refreshBackgroundTask()
                }
                return
            }
        }

        // For long-running audio processing, manage time intelligently
        if remainingTime < 600 { // Less than 10 minutes
            AppLog.shared.backgroundProcessing("Background time running low (\(Int(remainingTime))s remaining)", level: .debug)

            // Notify current job about time constraints
            if let job = currentJob {
                AppLog.shared.backgroundProcessing("Current job: \(job.type.displayName) - Progress: \(Int(job.progress * 100))%", level: .debug)
            }
        }

        // Try to complete processing gracefully when very low on time
        if remainingTime < 120 { // Less than 2 minutes
            AppLog.shared.backgroundProcessing("Background time critically low (\(Int(remainingTime))s), will attempt graceful shutdown soon", level: .error)
            // Allow the current processing chunk to complete if possible
        }

        // Force shutdown when almost expired to prevent sudden termination
        if remainingTime < 30 {
            AppLog.shared.backgroundProcessing("Background time almost expired (\(Int(remainingTime))s), initiating graceful shutdown", level: .error)
            Task { @MainActor in
                await self.handleBackgroundTaskExpiration()
            }
        }
    }

    /// Refresh the background task to avoid iOS warnings about long-running tasks
    /// This ends the current task and immediately starts a new one
    private func refreshBackgroundTask() async {
        #if os(macOS)
        // Mac activities cover the whole queue and do not expire on a timer.
        return
        #else
        guard backgroundTaskID != .invalid else { return }

        AppLog.shared.backgroundProcessing("Refreshing background task to avoid iOS 30-second warning", level: .debug)

        // Get the current task name before ending
        let hasActiveJob = currentJob != nil

        // End the current background task
        let oldTaskID = backgroundTaskID
        PlatformBackgroundTask.end(backgroundTaskID)
        backgroundTaskID = .invalid
        backgroundTaskStartTime = nil
        AppLog.shared.backgroundProcessing("Ended old task: \(oldTaskID.rawValue)", level: .debug)

        // Immediately start a new one if we still have an active job
        if hasActiveJob {
            // Don't cancel the monitor, we'll keep using it
            await beginBackgroundTask()
        }
        #endif
    }

    // MARK: - Notifications

    func sendNotification(title: String, body: String, identifier: String? = nil, userInfo: [String: Any] = [:]) async {
        // Check if we have notification permission first
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if identifier == Self.coolingNoticeID {
            guard coolingVisibility == .background, !coolingJobs.isEmpty,
                  settings.authorizationStatus == .authorized else { return }
        }

        // Request permission if not yet determined
        if settings.authorizationStatus == .notDetermined {
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .badge, .sound])
                if granted {
                    AppLog.shared.backgroundProcessing("Notification permission granted")
                } else {
                    AppLog.shared.backgroundProcessing("Notification permission denied by user")
                    return
                }
            } catch {
                // On macOS this commonly fails until the user enables
                // notifications in System Settings — not a real error.
                AppLog.shared.backgroundProcessing("Notification permission request failed: \(error.localizedDescription)", level: .debug)
                return
            }
        } else if settings.authorizationStatus != .authorized {
            AppLog.shared.backgroundProcessing("Notification not sent - permission denied or restricted")
            return
        }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let badgeCount = getActiveJobCount()
        content.badge = NSNumber(value: badgeCount)

        // Add user info for handling notification taps
        var finalUserInfo = userInfo
        finalUserInfo["timestamp"] = Date().timeIntervalSince1970
        content.userInfo = finalUserInfo

        let request = UNNotificationRequest(
            identifier: identifier ?? UUID().uuidString,
            content: content,
            trigger: nil // Immediate delivery
        )

        do {
            try await UNUserNotificationCenter.current().add(request)
            AppLog.shared.backgroundProcessing("Sent notification: \(title)", level: .debug)
        } catch {
            AppLog.shared.backgroundProcessing("Failed to send notification: \(error.localizedDescription)", level: .error)
        }
    }

    private func sendProgressNotification(for job: ProcessingJob) async {
        let progress = Int(job.progress * 100)
        let title = "Processing \(job.type.displayName)"
        let body = "\(job.recordingName) - \(progress)% complete"

        await sendNotification(
            title: title,
            body: body,
            identifier: "progress_\(job.id.uuidString)",
            userInfo: [
                "jobId": job.id.uuidString,
                "jobType": job.type.displayName,
                "progress": job.progress
            ]
        )
    }

    /// Returns the count used for the app icon badge.
    ///
    /// Only jobs that are actively pending work should contribute to the badge.
    /// Interrupted/failed/cancelled jobs should not keep a stale badge visible,
    /// because there is no active notification workload for the user to clear.
    private func getActiveJobCount() -> Int {
        activeJobs.filter { job in
            switch job.status {
            case .ready, .queued, .processing:
                return true
            case .completed, .failed, .cancelled, .interrupted:
                return false
            }
        }.count
    }

    private func clearNotificationBadge() async {
        do {
            try await UNUserNotificationCenter.current().setBadgeCount(0)
        } catch {
            AppLog.shared.backgroundProcessing("Failed to clear notification badge: \(error.localizedDescription)", level: .error)
        }
    }

    // MARK: - Stale Job Cleanup

    /// Reconciles jobs that are stuck in `processing` without a live task, or exceed timeout.
    func cleanupStaleJobs() async {
        guard canUseLoadedJobStore else {
            AppLog.shared.backgroundProcessing(
                "Stale-job cleanup withheld because processing-job storage is unavailable",
                level: .fault
            )
            return
        }
        guard !isCleaningUpStaleJobs else { return }
        isCleaningUpStaleJobs = true
        defer { isCleaningUpStaleJobs = false }

        let processingTimeoutThreshold: TimeInterval = 3600 // 1 hour hard timeout
        let orphanedProcessingThreshold: TimeInterval = 120 // 2 minute grace period
        let now = Date()
        var reconciledCount = 0

        for job in activeJobs where job.status == .processing {
            // Use processingStartTime (when the job actually began processing) for timeout,
            // falling back to startTime for jobs rehydrated from Core Data where it's unavailable.
            let effectiveStart = job.processingStartTime ?? job.startTime
            let timeSinceProcessingBegan = now.timeIntervalSince(effectiveStart)
            let isCurrentInProcess = currentJob?.id == job.id
            let hasExternalTask = externalTaskHandles[job.id] != nil

            if timeSinceProcessingBegan > processingTimeoutThreshold {
                let timeoutMessage = "Job timed out after \(Int(timeSinceProcessingBegan/60)) minutes"

                // Write the failure status first, before cancelling the task.
                let failedJob = job.withStatus(.failed(timeoutMessage))
                do {
                    try await updateJob(failedJob)
                    reconciledCount += 1
                } catch {
                    jobLoadError = "Stale job cleanup could not save its reconciliation: \(error.localizedDescription)"
                    AppLog.shared.backgroundProcessing(
                        "Could not persist timed-out job state: \(error.localizedDescription)",
                        level: .error
                    )
                }

                // Cancel live task handles. Set cancellationReason so the task's
                // CancellationError catch block doesn't overwrite .failed with .cancelled.
                // Keep currentJob/currentTaskHandle bound — the task's natural exit path
                // (after the do/catch) will clear them and schedule the next queued job,
                // preventing overlapping execution if cancellation takes time to propagate.
                if isCurrentInProcess {
                    cancellationReason = timeoutMessage
                    currentTaskHandle?.cancel()
                }
                if let externalTask = externalTaskHandles.removeValue(forKey: job.id) {
                    externalTask.cancel()
                }
                continue
            }

            // If no task is actively associated with this processing job, reconcile it out of active state.
            if !isCurrentInProcess && !hasExternalTask && timeSinceProcessingBegan > orphanedProcessingThreshold {
                let interruptedJob = job.withStatus(.interrupted("Processing stopped unexpectedly"))
                do {
                    try await updateJob(interruptedJob)
                    reconciledCount += 1
                } catch {
                    jobLoadError = "Stale job cleanup could not save its reconciliation: \(error.localizedDescription)"
                    AppLog.shared.backgroundProcessing(
                        "Could not persist orphaned job state: \(error.localizedDescription)",
                        level: .error
                    )
                }
            }
        }

        if reconciledCount > 0 {
            AppLog.shared.backgroundProcessing("Reconciled \(reconciledCount) stale/orphaned processing job(s)")
            objectWillChange.send()

            // Re-queue interrupted jobs after reconciliation (suppress notifications from periodic monitor).
            await resumeInterruptedJobs(notify: false)
        restoreCoolingJobs()
            if currentJob == nil && activeJobs.contains(where: { $0.status == .queued }) {
                await processNextJob()
            }
        }
    }

    // MARK: - Manual Cleanup Functions

    private func isRecoveryJob(_ id: UUID) -> Bool {
        recoveryIssues.contains { $0.jobID == id }
    }

    private func removeRecoveryIssues(for jobIDs: Set<UUID>) {
        recoveryIssues.removeAll { issue in
            guard let jobID = issue.jobID else { return false }
            return jobIDs.contains(jobID)
        }
    }

    /// Manually cleanup all failed and completed jobs.
    func cleanupCompletedJobs() async throws {
        try requireLoadedJobStore()
        let deletedIDs = try coreDataManager.deleteCompletedProcessingJobIdentities()
        let deletedCount = deletedIDs.count

        // Include malformed rows which have no activeJobs projection.
        let removedJobIDs = Set(deletedIDs.compactMap { $0 })
        removedJobIDs.forEach(MLXSummaryJob.clear)
        activeJobs.removeAll { removedJobIDs.contains($0.id) }
        removeRecoveryIssues(for: removedJobIDs)

        AppLog.shared.backgroundProcessing("Cleaned up \(deletedCount) completed/failed jobs")

        // Update UI
        await MainActor.run {
            self.objectWillChange.send()
        }
    }

    /// Cancel all processing and queued jobs
    func cancelAllJobs() async {
        for id in coolingJobs { await cancelJob(id: id) }
        // Cancel the running task handle — the Task's catch block will handle
        // status update and cleanup for the active job
        currentTaskHandle?.cancel()

        // Cancel all external task handles. Keep a handle and the in-memory
        // pending state when its cancellation save fails.
        var externallyCancelledCount = 0
        for (id, task) in externalTaskHandles {
            task.cancel()
            // Update external job status to cancelled
            if let index = activeJobs.firstIndex(where: { $0.id == id }) {
                let cancelledJob = activeJobs[index].withStatus(.cancelled)
                do {
                    try await updateJob(cancelledJob)
                    externalTaskHandles.removeValue(forKey: id)
                    externallyCancelledCount += 1
                } catch {
                    AppLog.shared.backgroundProcessing(
                        "Could not persist external-job cancellation; retaining it for retry: \(error.localizedDescription)",
                        level: .error
                    )
                }
            }
        }

        // Cancel all queued jobs (these don't have task handles)
        let queuedJobs = activeJobs.filter { $0.status == .queued }
        var queuedCancelledCount = 0
        for job in queuedJobs {
            let cancelledJob = job.withStatus(.cancelled)
            do {
                try await updateJob(cancelledJob)
                queuedCancelledCount += 1
            } catch {
                AppLog.shared.backgroundProcessing(
                    "Could not persist queued-job cancellation; retaining it for retry: \(error.localizedDescription)",
                    level: .error
                )
            }
        }

        let totalCancelled = (currentJob != nil ? 1 : 0) + externallyCancelledCount + queuedCancelledCount
        if totalCancelled > 0 {
            AppLog.shared.backgroundProcessing("Cancelling \(totalCancelled) jobs")
        }
    }

    /// Force cleanup all jobs (nuclear option)
    func clearAllJobs() async throws {
        try requireLoadedJobStore()

        // Remove all jobs from Core Data
        let allJobEntries = try coreDataManager.getAllProcessingJobs()
        var deletedJobIDs: Set<UUID> = []
        for jobEntry in allJobEntries {
            try coreDataManager.deleteProcessingJob(jobEntry)
            if let id = jobEntry.id {
                deletedJobIDs.insert(id)
            }
        }

        // Clear from memory
        deletedJobIDs.forEach(MLXSummaryJob.clear)
        activeJobs.removeAll { deletedJobIDs.contains($0.id) }
        cancelledPreparationJobIDs.subtract(deletedJobIDs)
        recoveryIssues.removeAll()
        currentJob = nil

        AppLog.shared.backgroundProcessing("Cleared all background processing jobs")

        // Update UI
        await MainActor.run {
            self.objectWillChange.send()
        }
    }
}

// MARK: - Background Processing Errors

@MainActor
func persistBackgroundTranscript(
    _ transcriptData: TranscriptData,
    using appCoordinator: AppDataCoordinator?
) throws -> UUID {
    try Task.checkCancellation()
    guard let appCoordinator else {
        throw BackgroundProcessingError.processingFailed(
            "App data coordinator is unavailable while saving the transcript"
        )
    }

    guard let recordingId = transcriptData.recordingId,
          try appCoordinator.coreDataManager.fetchRecording(id: recordingId) != nil else {
        throw BackgroundProcessingError.recordingIdentityUnavailable(transcriptData.recordingURL)
    }

    try Task.checkCancellation()
    guard let transcriptId = try appCoordinator.addTranscript(
        for: recordingId,
        segments: transcriptData.segments,
        speakerMappings: transcriptData.speakerMappings,
        engine: transcriptData.engine,
        processingTime: transcriptData.processingTime,
        confidence: transcriptData.confidence
    ) else {
        throw BackgroundProcessingError.processingFailed(
            "Failed to persist the completed transcript"
        )
    }

    return transcriptId
}

func requiredRecordingID(_ recordingId: UUID?, for recordingURL: URL) throws -> UUID {
    guard let recordingId else {
        throw BackgroundProcessingError.recordingIdentityUnavailable(recordingURL)
    }
    return recordingId
}

enum BackgroundProcessingError: LocalizedError {
    case jobAlreadyRunning
    case noActiveJob
    case jobNotFound
    case processingFailed(String)
    /// The durable job/recording store could not authorize this operation. A
    /// caller must not fall back to direct processing when this boundary fails.
    case persistenceUnavailable(String)
    case timeoutError
    case resourceUnavailable
    case queueFull
    case invalidJobType
    case fileNotFound(String)
    case invalidAudioFormat(String)
    case recordingIdentityUnavailable(URL)
    /// The recording row was deleted while its transcription was still running, so
    /// the finished transcript has nothing to attach to.
    case recordingDeletedDuringProcessing

    var errorDescription: String? {
        switch self {
        case .jobAlreadyRunning:
            return "A processing job is already running. Please wait for it to complete."
        case .noActiveJob:
            return "No active processing job found."
        case .jobNotFound:
            return "The specified job could not be found."
        case .processingFailed(let message):
            return "Processing failed: \(message)"
        case .persistenceUnavailable(let message):
            return "Processing storage is unavailable: \(message)"
        case .timeoutError:
            return "Processing job timed out"
        case .resourceUnavailable:
            return "Required resources are not available"
        case .queueFull:
            return "Processing queue is full"
        case .invalidJobType:
            return "Invalid job type specified"
        case .fileNotFound(let message):
            return "File not found: \(message)"
        case .invalidAudioFormat(let message):
            return "Invalid audio format: \(message)"
        case .recordingIdentityUnavailable:
            return "Recording identity is unavailable for the selected audio source"
        case .recordingDeletedDuringProcessing:
            return "This recording was deleted while the transcription was running, "
                + "so the new transcript could not be saved."
        }
    }
}

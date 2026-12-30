//
//  MLXSwiftEngine.swift
//  BisonNotes AI
//
//  On-device MLX Swift summarization engine.
//

import Foundation

// MARK: - Settings Keys

enum MLXSwiftSettingsKeys {
    static let enabled = "mlxSwiftExperimentalEnabled"
    static let modelId = "mlxSwiftModelId"
    static let maxTokens = "mlxSwiftMaxTokens"
    static let contextTokens = "mlxSwiftContextTokens"
    static let temperature = "mlxSwiftTemperature"
    static let topK = "mlxSwiftTopK"
    static let topP = "mlxSwiftTopP"
    static let repetitionPenalty = "mlxSwiftRepeatPenalty"
    static let inFlightDownloadModelID = "mlxSwiftInFlightDownloadModelID"

    static let smallModelId = "prism-ml/Ternary-Bonsai-2-2B-mlx-2bit"
    static let defaultModelId = "prism-ml/Ternary-Bonsai-2-4B-mlx-2bit"
    static let largeModelId = "prism-ml/Ternary-Bonsai-2-9B-mlx-2bit"
    static let macModelId = "prism-ml/Ternary-Bonsai-2.5-27B-mlx-2bit"
    static let bonsai2IDs: Set<String> = [smallModelId, defaultModelId, largeModelId, macModelId]
    static let legacyNoticeShown = "hasShownLegacyBonsaiUpgradeNotice"
    static let draftEnabled = "bonsai25DraftEnabled"
    static let draftRAMGB: Double = 24

    static func supportsDraft(for id: String, ramGB: Double) -> Bool {
        id == macModelId && isSelectableOnCurrentPlatform(id) && ramGB >= draftRAMGB
    }

    static func canDownload(_ id: String) -> Bool {
        bonsai2IDs.contains(id) && isSelectableOnCurrentPlatform(id)
    }

    static let legacySmallModelId = "prism-ml/Ternary-Bonsai-1.7B-mlx-2bit"
    static let legacyDefaultModelId = "prism-ml/Ternary-Bonsai-4B-mlx-2bit"
    static let legacyLargeModelId = "prism-ml/Ternary-Bonsai-8B-mlx-2bit"
    static let legacyMacModelId = "prism-ml/Ternary-Bonsai-27B-mlx-2bit"
    static let legacyIDs: Set<String> = [legacySmallModelId, legacyDefaultModelId, legacyLargeModelId, legacyMacModelId]

    static func isInstalledLegacyModel(_ id: String) -> Bool {
        #if canImport(MLXLLM) && canImport(MLXLMCommon)
        return legacyIDs.contains(id) && isSelectableOnCurrentPlatform(id) && LocalMLXModels.isComplete(id)
        #else
        return false
        #endif
    }

    static var hasInstalledLegacyModels: Bool {
        legacyIDs.contains(where: isInstalledLegacyModel)
    }

    static func contextSize(for id: String, thinking: Bool) -> Int {
        let context = UserDefaults.standard.object(forKey: contextTokens) as? Int
            ?? DeviceCapabilities.onDeviceAIContextSize
        // Reserve room for the full 8K thinking response plus its prompt.
        return thinking && bonsai2IDs.contains(id) ? max(context, 12_288) : context
    }

    static let defaultMaxTokens = 2700

    // MARK: Device Tiers

    /// Smallest amount of RAM any MLX model runs on.
    static let minimumSupportedRAMGB: Double = 4.0

    /// Minimum device RAM in GB required by each model. Mirrors
    /// `MLXModelOption.requiredRAM`, but lives here so migrations and iCloud
    /// restore can pick a runnable model without depending on the settings view.
    static let minimumRAMGB: [String: Double] = [
        smallModelId: 4.0,
        defaultModelId: 6.0,
        largeModelId: 8.0,
        legacySmallModelId: 4,
        legacyDefaultModelId: 6,
        legacyLargeModelId: 8,
        legacyMacModelId: 16,
        macModelId: 16.0
    ]

    /// The model a device should start on when nothing has been chosen yet.
    /// Returns nil below the 4GB floor, where MLX is unavailable entirely.
    /// The 9B model is opt-in.
    static func recommendedModelId(forRAM ramGB: Double) -> String? {
        guard ramGB >= minimumSupportedRAMGB else { return nil }
        return ramGB < 6.0 ? smallModelId : defaultModelId
    }

    /// Clamps a model id to one this device can actually run. A selection
    /// carried over from a larger device (or from the Mac-only 27B catalog)
    /// would otherwise strand the engine on a model it can never load.
    static func supportedModelId(
        _ modelId: String?, forRAM ramGB: Double,
        installedLegacy: (String) -> Bool = isInstalledLegacyModel
    ) -> String? {
        guard let modelId,
              let requiredRAM = minimumRAMGB[modelId],
              ramGB >= requiredRAM,
              isSelectableOnCurrentPlatform(modelId),
              bonsai2IDs.contains(modelId) || (legacyIDs.contains(modelId) && installedLegacy(modelId)) else {
            return recommendedModelId(forRAM: ramGB)
        }
        return modelId
    }

    /// Writes a runnable model id into `defaults` when the stored one is
    /// missing or too large for this device, leaving a valid choice untouched.
    /// Call this wherever MLX is turned on, so the engine never starts out
    /// pointing at a model the device cannot load.
    @discardableResult
    static func normalizeStoredModelId(
        in defaults: UserDefaults = .standard,
        ramGB: Double
    ) -> String? {
        let stored = defaults.string(forKey: modelId)
        guard let supported = supportedModelId(stored, forRAM: ramGB) else { return nil }
        if stored != supported {
            defaults.set(supported, forKey: modelId)
        }
        return supported
    }

    private static func isSelectableOnCurrentPlatform(_ modelId: String) -> Bool {
        #if os(macOS)
        return true
        #else
        return modelId != macModelId && modelId != legacyMacModelId
        #endif
    }
}

// MARK: - Download Manager

@MainActor
final class MLXSwiftDownloadManager: ObservableObject {
    static let shared = MLXSwiftDownloadManager()

    @Published var isDownloading = false
    @Published var downloadProgress: Double = 0
    @Published var downloadError: String?
    @Published private(set) var isModelDownloaded = false

    private var downloadTask: Task<Void, Never>?
    /// Bumped by every start and every cancel, so a task that is still unwinding
    /// can tell whether the published state below is still its own to clear.
    private var downloadGeneration = 0
    /// Cancelled downloads that have not finished unwinding, counted per model.
    /// They no longer own the published state — the user may start another
    /// immediately — but their blobs may still be landing.
    ///
    /// Keyed by model rather than counted globally because `removeHubBlobCache`
    /// deletes one model's Hub repository: a writer still unwinding for model A
    /// cannot be holding model B's blobs, so it must not defer B's cleanup. The
    /// whole-cache sweep is the exception and still waits for all of them.
    private var unwindingCancelledDownloads: [String: Int] = [:]
    /// The model the running download task is fetching. Not `modelId`, which
    /// follows the user's selection and may have moved on since the task began.
    private var activeDownloadModelID: String?
    /// Blob caches a finished download could not remove because a cancelled task
    /// for the same model was still writing. Drained as soon as that model has no
    /// writer left; the maintenance sweep is a backstop, not the owner, because it
    /// waits on every unwinding task and cannot run while one of them is stuck.
    private var deferredBlobCleanups: Set<String> = []
    private var isCacheMaintenanceInProgress = false
    private var cacheMaintenanceYieldRequested = false
    /// Only one model downloads at a time, so a second request while one is queued
    /// deliberately replaces it — the user changed their mind about which model to
    /// fetch, and the earlier request never started writing anything.
    private var queuedDownloadModelID: String?
    /// Deletions are not interchangeable: each one frees a different model's files.
    /// A single slot silently dropped the first of two deletes requested during the
    /// same sweep, leaving gigabytes the user asked to reclaim on disk.
    private var queuedModelDeletionIDs: [String] = []
    @Published private(set) var isDownloadQueued = false
    /// What the manager is waiting on, for the settings UI to show. A queued
    /// download reports no progress and is not `isDownloading`, and a queued
    /// deletion sets no flag at all, so without this the user's tap looked like a
    /// dead button for as long as the sweep ran. Always recomputed from the queued
    /// state by `updateDeferredMaintenanceNotice` rather than assigned ad hoc, so
    /// it cannot outlive or contradict what is actually pending.
    @Published private(set) var deferredMaintenanceNotice: String?
    private let downloadOperation: (@MainActor (String) async throws -> Void)?
    private let blobCleanup: (@MainActor (String) -> Void)?

    var modelId: String {
        UserDefaults.standard.string(forKey: MLXSwiftSettingsKeys.modelId)
            ?? MLXSwiftSettingsKeys.defaultModelId
    }

    var pendingModelID: String? { activeDownloadModelID ?? queuedDownloadModelID }

    var downloadDisplayName: String {
        let id = pendingModelID ?? modelId
        return MLXModelOption.current.first { $0.id == id }?.displayName ?? "On-Device AI"
    }

    init(
        downloadOperation: (@MainActor (String) async throws -> Void)? = nil,
        blobCleanup: (@MainActor (String) -> Void)? = nil
    ) {
        self.downloadOperation = downloadOperation
        self.blobCleanup = blobCleanup
        refreshModelStatus()
    }

    func refreshModelStatus() {
        #if canImport(MLXLLM) && canImport(MLXLMCommon)
        isModelDownloaded = checkModelExists()
        #else
        isModelDownloaded = false
        #endif
    }

    /// Reserves the Hub cache for the off-main maintenance sweep. Both this
    /// method and `startDownload()` run on the main actor, so acquisition and
    /// download startup are mutually exclusive rather than a check followed by
    /// an unprotected filesystem operation.
    @discardableResult
    func beginCacheMaintenance() -> Bool {
        guard !isDownloading, unwindingCancelledDownloads.isEmpty, !isCacheMaintenanceInProgress else {
            return false
        }
        isCacheMaintenanceInProgress = true
        cacheMaintenanceYieldRequested = false
        return true
    }

    /// Releases the cache reservation after the detached filesystem sweep has
    /// finished.
    func endCacheMaintenance() {
        isCacheMaintenanceInProgress = false
        cacheMaintenanceYieldRequested = false

        let deletionIDs = queuedModelDeletionIDs
        queuedModelDeletionIDs = []
        updateDeferredMaintenanceNotice()
        for deletionID in deletionIDs {
            deleteModelNow(for: deletionID)
        }

        if let downloadID = queuedDownloadModelID {
            queuedDownloadModelID = nil
            isDownloadQueued = false
            startDownload(for: downloadID)
        }
    }

    var shouldYieldCacheMaintenance: Bool {
        cacheMaintenanceYieldRequested
    }

    private func updateDeferredMaintenanceNotice() {
        let pendingDeletions = queuedModelDeletionIDs.count
        switch (isDownloadQueued, pendingDeletions) {
        case (false, 0):
            deferredMaintenanceNotice = nil
        case (true, 0):
            deferredMaintenanceNotice = "Waiting for cache maintenance to finish before downloading."
        case (false, 1):
            deferredMaintenanceNotice = "Model deletion will run after cache maintenance finishes."
        case (false, let count):
            deferredMaintenanceNotice = "\(count) model deletions will run after cache maintenance finishes."
        case (true, _):
            deferredMaintenanceNotice = "A model download and deletion will run after cache maintenance finishes."
        }
    }

    func startDownload() {
        startDownload(for: modelId)
    }

    func startDownload(for id: String) {
        guard !isDownloading, MLXSwiftSettingsKeys.canDownload(id) else { return }
        if isCacheMaintenanceInProgress {
            queuedDownloadModelID = id
            isDownloadQueued = true
            cacheMaintenanceYieldRequested = true
            SummaryManager.shared.getiCloudManager().operationCoordinator.requestCacheMaintenanceYield()
            downloadError = nil
            downloadProgress = 0
            // Queuing is only acceptable while the user can see it happening.
            // `MLXSwiftSettingsView` renders this alongside a cancel button.
            updateDeferredMaintenanceNotice()
            return
        }
        updateDeferredMaintenanceNotice()

        downloadGeneration += 1
        let generation = downloadGeneration
        isDownloading = true
        activeDownloadModelID = id
        downloadError = nil
        downloadProgress = 0
        UserDefaults.standard.set(id, forKey: MLXSwiftSettingsKeys.inFlightDownloadModelID)

        downloadTask = Task { [weak self] in
            guard let self else { return }
            defer { self.finishDownloadTask(for: id, generation: generation) }
            guard !Task.isCancelled, self.downloadGeneration == generation else { return }
            do {
                if let operation = self.downloadOperation {
                    try await operation(id)
                } else {
                    #if canImport(MLXLLM) && canImport(MLXLMCommon)
                    try await self.performDownload(modelID: id, generation: generation)
                    #else
                    throw NSError(domain: "MLXSwift", code: -1,
                                  userInfo: [NSLocalizedDescriptionKey: "MLX libraries not available"])
                    #endif
                }
                // No suspension between the ownership check and removal: a
                // cancelled task must never delete a replacement download's blobs.
                guard !Task.isCancelled, self.downloadGeneration == generation else { return }
                self.cleanUpCompletedDownload(for: id)
                if self.modelId == id { self.isModelDownloaded = true }
                AppLog.shared.summarization("[MLXSwift] Model pre-download complete: \(id)")
            } catch {
                if !Task.isCancelled, self.downloadGeneration == generation {
                    self.downloadError = error.localizedDescription
                    AppLog.shared.summarization(
                        "[MLXSwift] Download failed: \(error.localizedDescription)", level: .error
                    )
                }
            }
        }
    }

    private func finishDownloadTask(for id: String, generation: Int) {
        if downloadGeneration == generation {
            isDownloading = false
            downloadTask = nil
            activeDownloadModelID = nil
            if UserDefaults.standard.string(forKey: MLXSwiftSettingsKeys.inFlightDownloadModelID) == id {
                UserDefaults.standard.removeObject(forKey: MLXSwiftSettingsKeys.inFlightDownloadModelID)
            }
        } else {
            // Cancelled, and the state above belongs to whoever replaced
            // us. Only report that this task has stopped writing. The
            // in-flight marker is left alone: it names the download that
            // owns it now, and clearing it could expose blobs still landing.
            releaseUnwindingWriter(for: id)
        }
        // Whichever branch ran, this task has stopped writing. If it was the
        // last one, any cleanup an earlier finish had to skip can run now.
        drainDeferredBlobCleanups()
    }

    private func cleanUpCompletedDownload(for id: String) {
        // Older cancelled tasks may still be writing even when the current task
        // finishes, and deleting the shared blob cache under them would take the
        // bytes they are still landing. Remember the work instead of dropping it:
        // the maintenance sweep cannot be the owner here, because `beginCacheMaintenance`
        // is gated on the same counter and a Hub download that never observes its
        // cancellation would leave a full duplicate of the model on disk forever.
        guard unwindingCancelledDownloads[id] == nil else {
            deferredBlobCleanups.insert(id)
            return
        }
        // A restarted download of the same model supersedes any cleanup still
        // pending for it; removing the entry keeps the drain from repeating it.
        deferredBlobCleanups.remove(id)
        removeBlobCache(for: id)
    }

    private func releaseUnwindingWriter(for id: String) {
        guard let remaining = unwindingCancelledDownloads[id] else { return }
        if remaining > 1 {
            unwindingCancelledDownloads[id] = remaining - 1
        } else {
            unwindingCancelledDownloads.removeValue(forKey: id)
        }
    }

    /// Runs the cleanups deferred above, for each model that no longer has a task
    /// writing to its Hub repository. A download in flight counts as such a writer
    /// only for the model it is fetching, whose blobs are what it resumes from.
    private func drainDeferredBlobCleanups() {
        guard !deferredBlobCleanups.isEmpty else { return }
        let ready = deferredBlobCleanups.filter { id in
            unwindingCancelledDownloads[id] == nil && activeDownloadModelID != id
        }
        guard !ready.isEmpty else { return }
        deferredBlobCleanups.subtract(ready)
        for id in ready {
            removeBlobCache(for: id)
        }
    }

    private func removeBlobCache(for id: String) {
        if let cleanup = blobCleanup {
            cleanup(id)
        } else {
            #if canImport(MLXLLM) && canImport(MLXLMCommon)
            removeHubBlobCache(for: id)
            #endif
        }
    }

    func cancelDownload() {
        if downloadTask == nil, queuedDownloadModelID != nil {
            // A queued request has not started writing yet. Clear it here rather
            // than letting cache maintenance release start a download the user
            // already cancelled.
            queuedDownloadModelID = nil
            isDownloadQueued = false
            // Any queued deletion still stands; the notice re-derives itself so it
            // describes what is actually left rather than the cancelled download.
            updateDeferredMaintenanceNotice()
        }
        if downloadTask != nil {
            // Cleared here rather than only in the task's `defer`: a Hub download
            // need not observe cancellation promptly, and leaving `isDownloading`
            // true until it unwound made the user's next tap on Download a silent
            // no-op. The unwinding task is counted instead, so the cache sweep
            // still keeps off the blobs it may still be writing. It is counted
            // against the model it is actually fetching, not the current
            // selection, which the user may have changed since it started.
            if let id = activeDownloadModelID {
                unwindingCancelledDownloads[id, default: 0] += 1
            }
            downloadGeneration += 1
        }
        downloadTask?.cancel()
        downloadTask = nil
        activeDownloadModelID = nil
        isDownloading = false
        downloadProgress = 0
        downloadError = nil
    }

    func deleteModel(id: String) {
        #if canImport(MLXLLM) && canImport(MLXLMCommon)
        guard MLXSwiftSettingsKeys.minimumRAMGB[id] != nil, pendingModelID != id else { return }
        if isCacheMaintenanceInProgress {
            if !queuedModelDeletionIDs.contains(id) {
                queuedModelDeletionIDs.append(id)
            }
            cacheMaintenanceYieldRequested = true
            SummaryManager.shared.getiCloudManager().operationCoordinator.requestCacheMaintenanceYield()
            // Not `downloadError`: this is not a failure, and a download queued
            // afterwards used to clear it, hiding the pending deletion entirely.
            updateDeferredMaintenanceNotice()
            return
        }
        deleteModelNow(for: id)
        #endif
    }

    private func deleteModelNow(for id: String) {
        #if canImport(MLXLLM) && canImport(MLXLMCommon)
        do {
            try removeModelFiles(for: id)
            if modelId == id {
                MLXSwiftSettingsKeys.normalizeStoredModelId(ramGB: DeviceCapabilities.totalRAMInGB)
            }
            refreshModelStatus()
            AppLog.shared.summarization("[MLXSwift] Model deleted: \(id)")
        } catch {
            downloadError = "Failed to delete: \(error.localizedDescription)"
            AppLog.shared.summarization("[MLXSwift] Delete failed: \(error.localizedDescription)", level: .error)
        }
        #endif
    }
}

// MARK: - Engine

final class MLXSwiftEngine: SummarizationEngine, ConnectionTestable {
    var name: String { "MLX Swift" }
    var engineType: String { "MLX Swift" }
    var description: String {
        "On-device summarization with MLX Swift."
    }
    var version: String {
        let modelId = UserDefaults.standard.string(forKey: MLXSwiftSettingsKeys.modelId)
            ?? MLXSwiftSettingsKeys.defaultModelId
        return modelId.components(separatedBy: "/").last ?? modelId
    }

    var metadataName: String {
        UserDefaults.standard.string(forKey: MLXSwiftSettingsKeys.modelId)
            ?? MLXSwiftSettingsKeys.defaultModelId
    }

    var isAvailable: Bool {
        guard UserDefaults.standard.bool(forKey: MLXSwiftSettingsKeys.enabled) else {
            return false
        }

        #if targetEnvironment(simulator)
        return true
        #else
        return DeviceCapabilities.supportsMLX
        #endif
    }

    #if canImport(MLXLLM) && canImport(MLXLMCommon)
    private let service = MLXSwiftService()
    #endif

    func testConnection() async -> Bool {
        isAvailable
    }

    func generateSummary(from text: String, contentType: ContentType) async throws -> String {
        let result = try await processComplete(text: text)
        return result.summary
    }

    func extractTasks(from text: String) async throws -> [TaskItem] {
        let result = try await processComplete(text: text)
        return result.tasks
    }

    func extractReminders(from text: String) async throws -> [ReminderItem] {
        let result = try await processComplete(text: text)
        return result.reminders
    }

    func extractTitles(from text: String) async throws -> [TitleItem] {
        let result = try await processComplete(text: text)
        return result.titles
    }

    func classifyContent(_ text: String) async throws -> ContentType {
        ContentAnalyzer.classifyContent(text)
    }

    func processComplete(text: String) async throws -> SummarizationResult {
        guard isAvailable else {
            throw SummarizationError.configurationRequired(
                message: "MLX Swift is not enabled. Enable it in AI Settings before using it."
            )
        }

        #if targetEnvironment(simulator)
        // The MLX allocator initializes Metal even for CPU arrays in this build.
        throw SummarizationError.configurationRequired(
            message: "On-device MLX summaries require a physical device."
        )
        #elseif canImport(MLXLLM) && canImport(MLXLMCommon)
        return try await service.processComplete(text: text)
        #else
        throw SummarizationError.configurationRequired(
            message: "MLX Swift libraries are not linked. Add the mlx-swift-lm package and link MLXLLM/MLXLMCommon."
        )
        #endif
    }
}

// MARK: - Response Cleanup

/// Removes reasoning-channel output that some thinking-capable models include
/// in their decoded response. Summary parsing must only receive the final answer.
enum MLXSwiftResponseCleaner {
    private static let reasoningTags = ["think", "analysis", "reasoning"]

    static func stripThinking(from text: String) -> String {
        var cleaned = text

        for tag in reasoningTags {
            cleaned = cleaned.replacingOccurrences(
                of: "(?is)<\(tag)>.*?</\(tag)>",
                with: "",
                options: .regularExpression
            )

            // A response can hit its token limit before the closing tag. Never
            // surface a partial reasoning trace as the generated summary.
            if let openTag = cleaned.range(of: "<\(tag)>", options: .caseInsensitive) {
                cleaned.removeSubrange(openTag.lowerBound...)
            }
        }

        cleaned = stripProseReasoningPreamble(from: cleaned)
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripProseReasoningPreamble(from text: String) -> String {
        let reasoningPrefix =
            #"(?is)^\s*(?:(?:here(?:'|’)s|here is)\s+(?:a\s+|the\s+|my\s+)?"#
            + #"(?:thinking|reasoning)(?:\s+process)?|(?:thinking|reasoning)(?:\s+process)?)\s*:"#
        guard text.range(of: reasoningPrefix, options: .regularExpression) != nil else {
            return text
        }

        if let summaryHeader = text.range(of: #"(?im)^##\s+summary\s*$"#, options: .regularExpression) {
            return String(text[summaryHeader.lowerBound...])
        }

        let finalAnswerMarker =
            #"(?im)^\s*(?:(?:here(?:'|’)s|here is)\s+the\s+)?"#
            + #"final\s+(?:answer|response|summary)\s*:\s*"#
        if let finalAnswer = text.range(of: finalAnswerMarker, options: .regularExpression) {
            return String(text[finalAnswer.upperBound...])
        }

        return text
    }
}

// MARK: - Prompts

/// Prompt text for the MLX Swift engine. Kept outside the MLX-only service so
/// tests can check it without linking MLX.
enum MLXSwiftPromptBuilder {
    static func systemInstruction(
        _ composer: SummaryPromptComposer, narrative: MLXNarrative, section: Bool = false
    ) -> String {
        let summaryItem = composer.summaryFormatting(
            "1. A summary based on what was actually discussed",
            customReplacement: "1. A summary written as \(SummaryPromptComposer.customInstructions) describe, based on what was actually discussed"
        )
        let summaryGuidance = composer.summaryFormatting(
            "Follow the request's summary detail instructions for the narrative summary. Focus on information that is personally relevant to the speaker "
                + "and actually appears in the transcript.",
            customReplacement: "Follow \(SummaryPromptComposer.customInstructions) for the narrative summary, using only what actually appears in the transcript."
        )
        return """
    You are an AI assistant specialized in processing audio transcripts. \
    Analyze the ACTUAL CONTENT of the transcript and extract only what is explicitly mentioned.

    CRITICAL:
    - Extract ONLY information that appears in the transcript itself
    - Think carefully enough to catch every explicit task, reminder, deadline, title topic, and important detail
    - Keep reasoning inside the model's thinking channel; after it closes, return only the final formatted sections
    - Do NOT generate placeholder text, examples, or generic content
    - Do NOT include tasks, reminders, or titles unless they are actually mentioned
    - If no tasks are mentioned, return an empty tasks section
    - If no reminders are mentioned, return an empty reminders section
    - Base titles on the ACTUAL topics discussed, not generic examples

    Provide:
    \(summaryItem)
    2. Actionable tasks (personal items only) - ONLY if explicitly mentioned in the transcript
    3. Time-sensitive reminders (personal appointments and deadlines) - ONLY if explicitly mentioned
    4. Suggested titles based on the ACTUAL main topics discussed

    \(summaryGuidance)
    \(narrative.guidance(section: section))
    """
    }

    /// The analysis prompt for a whole transcript or one chunk of it.
    static func completePrompt(
        transcript: String, _ composer: SummaryPromptComposer, section: Bool = false
    ) -> String {
        let detailInstructions = composer.detailInstructions(systemSetsLength: true)
        let summaryRequest: String
        let summaryFormat: String
        if section {
            summaryRequest = """
            1. Write the finished narrative for this portion of the recording using the system depth guidance.
               \(detailInstructions)
            """
            summaryFormat = """
            ## Summary
            ### [Specific topic of this discussion]
            [Fully develop this section from the transcript.]
            """
        } else if composer.ownsSummaryFormat {
            summaryRequest = """
            1. A SUMMARY written according to \(SummaryPromptComposer.customInstructions)
               \(detailInstructions)
               - Write about what was ACTUALLY discussed in the transcript, not generic examples.
            """
            summaryFormat = """
            ## Summary
            [Follow \(SummaryPromptComposer.customInstructions) and the system depth guidance]
            """
        } else {
            summaryRequest = """
            1. A STRUCTURED OUTLINE SUMMARY at the selected detail level
               \(detailInstructions)
               - Use sections: Overview, Key Facts, Important Notes, Conclusions.
               - Write about what was ACTUALLY discussed in the transcript, not generic examples.
            """
            summaryFormat = """
            ## Summary
            ### 1. Overview
            [Write a detailed overview based on what was actually discussed]

            ### 2. Key Facts & Details
            - [Extract specific facts, numbers, dates, and names that were mentioned]

            ### 3. Important Notes
            - [Extract important context or observations from the transcript]

            ### 4. Conclusions
            [Summarize conclusions or decisions that were actually made]
            """
        }

        return """
        Analyze the following transcript and extract the actual content discussed. \
        Base your response ONLY on what is actually mentioned in the transcript.

        \(summaryRequest)
        2. A list of actionable tasks (personal items only) - ONLY include tasks that are actually mentioned
        3. Time-sensitive reminders and deadlines - ONLY include reminders that are actually mentioned
        4. 3-5 suggested titles - Based on the ACTUAL topics discussed

        IMPORTANT FORMATTING RULES:
        - For tasks, reminders, and titles: Start each line with "- " followed directly by the text
        - Do NOT use prefixes like [Task 1], [Reminder 1], or [Title 1]
        - Do NOT include placeholder or example text - only extract what is actually in the transcript
        - If no tasks are mentioned, leave the Tasks section empty
        - If no reminders are mentioned, leave the Reminders section empty

        Format your response with clear sections:

        \(summaryFormat)

        ## Tasks
        [Only include tasks that are explicitly mentioned in the transcript. If none, leave empty.]

        ## Reminders
        [Only include reminders with dates/times that are explicitly mentioned. If none, leave empty.]

        ## Suggested Titles
        [Generate titles based on the actual main topics discussed in the transcript]

        Transcript:
        \(transcript)
        """
    }

    /// Used only for shorter inputs that required splitting to fit the context.
    static func consolidationPrompt(encodedChunks: String, _ composer: SummaryPromptComposer) -> String {
        let detailInstructions = composer.detailInstructions(systemSetsLength: true)
        let summaryFormat: String
        if composer.ownsSummaryFormat {
            summaryFormat = """
            ## Summary
            [One unified summary following \(SummaryPromptComposer.customInstructions) and the system depth guidance]
            """
        } else {
            summaryFormat = """
            ## Summary
            ### 1. Overview
            [Combined overview]

            ### 2. Key Facts & Details
            - [Merged facts from all chunks]

            ### 3. Important Notes
            - [Merged notes]

            ### 4. Conclusions
            [Combined conclusions]
            """
        }

        return """
        Merge these partial transcript analyses into one cohesive final result.

        Rules:
        - Combine the summaries into one unified summary at the selected detail level.
        \(detailInstructions)
        - Deduplicate tasks and reminders across chunks.
        - Keep the best 3-5 titles.
        - Write about what was ACTUALLY discussed, not generic examples.

        Use this format:

        \(summaryFormat)

        ## Tasks
        [Deduplicated tasks, or empty if none]

        ## Reminders
        [Deduplicated reminders, or empty if none]

        ## Suggested Titles
        [Best 3-5 titles]

        Partial analyses:
        \(encodedChunks)
        """
    }
}

// MARK: - Conditional MLXLLM Implementation

#if canImport(MLXLLM) && canImport(MLXLMCommon)
import MLXLLM
import MLX
import MLXLMCommon
#if canImport(UIKit)
import UIKit
#endif
import os

// MARK: MLX Memory Configuration for iOS

/// Configure MLX's Metal buffer cache for iOS jetsam constraints.
/// Must be called before any model loading.
private func configureMLXMemoryForIOS() {
    // The default cache limit scales with device RAM and can grow to several GB
    // during inference as intermediate buffers accumulate. On iOS this competes
    // with the jetsam budget. Apple's own docs recommend small cache sizes
    // (as low as 2 MB) for memory-constrained environments.
    //
    // 32 MB allows meaningful buffer reuse during token generation (where
    // intermediate sizes repeat) without letting the cache eat into headroom.
    let cacheLimit = 32 * 1024 * 1024 // 32 MB
    Memory.cacheLimit = cacheLimit

    let snapshot = Memory.snapshot()
    AppLog.shared.summarization(
        "[MLXSwift] Memory config: cacheLimit=\(cacheLimit / (1024*1024))MB, "
        + "active=\(snapshot.activeMemory / (1024*1024))MB, "
        + "cache=\(snapshot.cacheMemory / (1024*1024))MB"
    )
}

// MARK: Download Manager Hub Integration

extension MLXSwiftDownloadManager {
    private func performDownload(modelID id: String, generation: Int) async throws {
        let diskWriteSignpost = DiskWriteSignposts.begin(.modelDownload)
        defer { DiskWriteSignposts.end(diskWriteSignpost) }
        var files = LocalMLXModels.bonsaiFiles
        #if os(macOS)
        let includeDraft = id == MLXSwiftSettingsKeys.macModelId && BonsaiDraft.requested
        if includeDraft {
            if checkModelExists(modelId: id) { files = [] }
            files.append(BonsaiDraft.filename)
        }
        #endif
        try await LocalMLXModels.download(id: id, matching: files) { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.downloadGeneration == generation, self.isDownloading else { return }
                self.downloadProgress = progress.fractionCompleted
            }
        }

        #if os(macOS)
        if includeDraft && !BonsaiDraft.isInstalled { throw CocoaError(.fileReadCorruptFile) }
        #endif
        // The Hub downloads through a content-addressed blob cache and then
        // copies the result into its `downloadBase`, so a finished model sits on disk
        // twice — 15.8 GB for a 7.9 GB model.
        //
        // The blobs are only useful *during* a download: everything that resumes an
        // interrupted one lives in that cache, which is why disabling it outright is
        // the wrong fix. Once the materialized copy is complete they are dead weight,
        // so the owning task removes them after this method returns successfully.
        //
        // Gated on the model actually being usable: if the download was interrupted
        // after config.json landed, the blobs are what a retry resumes from and must
        // survive, and the manager must not report a partial model as downloaded.
        guard checkModelExists(modelId: id) else {
            throw NSError(
                domain: "MLXSwift",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "The model download did not finish materializing its weights."]
            )
        }
    }

    func checkModelExists() -> Bool {
        checkModelExists(modelId: modelId)
    }

    func checkModelExists(modelId: String) -> Bool {
        LocalMLXModels.isComplete(modelId)
    }

    private func removeModelFiles(for modelID: String) throws {
        let dir = LocalMLXModels.directory(modelID)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
        // The Hub client downloads through a content-addressed blob cache and then
        // copies into its `downloadBase`, so the directory above is only half of what
        // the model occupies. Removing just it left a full second copy behind — two
        // "deleted" models were still costing 3.3 GB. `CacheMaintenanceService` also
        // sweeps these, but a delete the user asked for should free the space now.
        removeHubBlobCache(for: modelID)
    }

    private func removeHubBlobCache(for modelId: String) {
        guard let hubRepo = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("huggingface", isDirectory: true)
            .appendingPathComponent("hub", isDirectory: true)
            .appendingPathComponent(
                CacheMaintenancePolicy.hubRepoDirectoryName(forModelID: modelId),
                isDirectory: true
            ),
            FileManager.default.fileExists(atPath: hubRepo.path) else {
            return
        }

        do {
            try FileManager.default.removeItem(at: hubRepo)
        } catch {
            AppLog.shared.fileManagement(
                "Could not remove blob cache for \(modelId): \(error.localizedDescription)",
                level: .error
            )
        }
    }
}

// MARK: MLX Service Actor

private actor MLXSwiftService {
    /// Extra generation room reserved for a selected Light thinking pass.
    /// This is deliberately below the previous always-on allowance.
    private static let thinkingTokenAllowance = 1_536

    private var draft: MTPDrafterContainer?
    private var modelContainer: ModelContainer?
    private var loadedModelId: String?
    /// Held outside actor isolation so the nonisolated deinit can unregister
    /// the memory-warning observer; NotificationCenter keeps block observers
    /// alive until `removeObserver`, regardless of the weak capture below.
    private let memoryObservers = LifecycleObserverTokens()
    private var hasMemoryObserver = false
    private var receivedMemoryWarning = false

    init() {}

    private func ensureMemoryObserver() {
        guard !hasMemoryObserver else { return }

        memoryObservers.add(NotificationCenter.default.addObserver(
            forName: PlatformLifecycle.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.handleMemoryWarning() }
        })
        hasMemoryObserver = true
    }

    private func handleMemoryWarning() {
        AppLog.shared.summarization("[MLXSwift] Memory warning received", level: .error)
        receivedMemoryWarning = true
        // Don't nil modelContainer here — if inference is running, the ChatSession
        // holds its own reference so it wouldn't free anything. Instead, we check
        // receivedMemoryWarning between chunks and after inference completes.
    }

    /// Unloads the model and clears the Metal buffer cache. Called after inference
    /// completes to return memory to the system.
    func unloadModel() {
        if modelContainer != nil {
            let before = Memory.snapshot()
            draft = nil
            modelContainer = nil
            loadedModelId = nil
            Memory.clearCache()
            let after = Memory.snapshot()
            let freed = Int(before.activeMemory + before.cacheMemory) - Int(after.activeMemory + after.cacheMemory)
            AppLog.shared.summarization(
                "[MLXSwift] Model unloaded — freed \(max(0, freed) / (1024 * 1024))MB "
                + "(active: \(after.activeMemory / (1024*1024))MB, cache: \(after.cacheMemory / (1024*1024))MB)"
            )
        } else {
            // Cancellation can arrive after allocating weights but before installing the container.
            Memory.clearCache()
        }
        receivedMemoryWarning = false
    }

    /// Check memory state and throw if we received a warning during processing.
    private func checkMemoryPressure() throws {
        guard !receivedMemoryWarning else {
            AppLog.shared.summarization("[MLXSwift] Aborting due to memory pressure", level: .error)
            throw SummarizationError.configurationRequired(
                message: "The device is running low on memory. Close other apps and try again, or use a cloud AI engine for large transcripts."
            )
        }
    }

    func processComplete(text: String) async throws -> SummarizationResult {
        let id = configuredModelId
        let name = MLXModelOption.available.first { $0.id == id }?.displayName ?? id
        let monitor = MLXRunMonitor(model: name)
        return try await MLXModelResourceCoordinator.shared.withExclusive {
            do {
                let result = try await monitor.run {
                    try await self.processCompleteUnlocked(text: text, modelID: id, monitor: monitor)
                }
                await self.unloadModel()
                return result
            } catch {
                await self.unloadModel()
                throw error
            }
        }
    }

    private func processCompleteUnlocked(
        text: String, modelID: String, monitor: MLXRunMonitor
    ) async throws -> SummarizationResult {
        ensureMemoryObserver()
        receivedMemoryWarning = false
        let container = try await loadContainer(modelID: modelID)
        try MLXInterruption.checkTemperature()
        let tokenizer = await container.tokenizer
        let count: @Sendable (String) -> Int = { text in tokenizer.encode(text: text, addSpecialTokens: false).count }
        let mode = MLXProcessingMode.current
        let workflow = MLXWorkflow(
            model: modelID, mode: mode, monitor: monitor, count: count,
            output: generationBudget(for: modelID, thinking: false),
            thinkingBudget: generationBudget(for: modelID, thinking: true),
            light: thinkingRequested(for: modelID) && MLXSummaryJob.current?.skipThinking != true
        ) { prompt, instructions, pass in
            try await self.generate(prompt: prompt, instructions: instructions, pass: pass, monitor: monitor)
        }
        return try await workflow.run(text)
    }

    private func generate(
        prompt: String, instructions: String, pass: MLXPass, monitor: MLXRunMonitor
    ) async throws -> String {
        try checkMemoryPressure()
        try await monitor.begin(pass)
        guard let container = modelContainer, let modelID = loadedModelId else { throw MLXInterruption.incomplete }
        let speculation = try draft.map { try SpeculativeDecodingConfig(mtpDrafter: $0, blockSize: 2) }
        let sampling = MLXSampling(
            modelID: modelID, thinking: pass.thinking, defaults: speculation == nil ? .standard : nil
        )
        let parameters = GenerateParameters(
            maxTokens: pass.tokenLimit ?? generationBudget(for: modelID, thinking: pass.thinking),
            maxKVSize: MLXSwiftSettingsKeys.contextSize(for: modelID, thinking: pass.thinking),
            kvBits: 4,
            kvGroupSize: 64,
            temperature: speculation == nil && (!pass.structured || pass.thinking) ? Float(sampling.temperature) : 0,
            topP: Float(sampling.topP),
            topK: sampling.topK,
            minP: 0,
            repetitionPenalty: Float(sampling.repetitionPenalty),
            repetitionContextSize: sampling.penaltyWindow,
            presencePenalty: speculation == nil ? sampling.presencePenalty : nil,
            presenceContextSize: sampling.penaltyWindow,
            prefill: .init(stepSize: 256)
        )
        let templateContext: [String: any Sendable]? = modelID == MLXSwiftSettingsKeys.legacyMacModelId
            ? ["enable_thinking": pass.thinking]
            : sampling.enableThinking.map { ["enable_thinking": $0] }

        let session = ChatSession(
            container,
            instructions: instructions,
            speculativeDecoding: speculation,
            generateParameters: parameters,
            additionalContext: templateContext
        )

        return try await readResponse(session, prompt: prompt, pass: pass, monitor: monitor)
    }

    private func readResponse(
        _ session: ChatSession, prompt: String, pass: MLXPass, monitor: MLXRunMonitor
    ) async throws -> String {
        var response = ""
        var completed = false
        var truncated = false
        do {
            try MLXGPUAccess.current?.check()
            for try await event in session.observe(to: prompt, using: MLXTokenCounter(monitor: monitor)) {
                try Task.checkCancellation()
                switch event {
                case .chunk(let fragment):
                    response += fragment
                case .reasoning:
                    continue
                case .info(let info):
                    completed = info.stopReason == .stop
                    truncated = info.stopReason == .length
                    AppLog.shared.summarization(
                        "[MLX] \(pass.title), thinking=\(pass.thinking), \(info.generationTokenCount) tokens, "
                        + "\(info.tokensPerSecond) tokens/s, stop=\(info.stopReason)"
                    )
                case .toolCall, .rejectedToolCall, .steering:
                    throw MLXInterruption.incomplete
                }
            }
        } catch {
            await session.synchronize()
            try Task.checkCancellation()
            if monitor.isRepeating { throw MLXStageFailure.Reason.repetition }
            throw error
        }
        // Cancellation ends an AsyncStream normally. Drain the GPU before releasing the exclusive model gate.
        await session.synchronize()
        try Task.checkCancellation()
        try MLXGPUAccess.current?.check()
        await monitor.publish()
        return try MLXStageFailure.validatedResponse(
            response, repeating: monitor.isRepeating, truncated: truncated, completed: completed
        )
    }

    /// Minimum available memory (in bytes) required before attempting to load the model.
    private static func minimumAvailableMemory(for id: String) -> UInt64 {
        // Allow room for the larger 9B weights and inference buffers.
        if id == MLXSwiftSettingsKeys.macModelId { return 10_000_000_000 }
        return id == MLXSwiftSettingsKeys.largeModelId ? 4_000_000_000 : 2_500_000_000
    }

    /// Returns the amount of memory the process can safely use before loading.
    /// On iOS this is the jetsam-limit headroom; on native Mac that
    /// API is unavailable/returns 0, so we read host VM stats for actual free RAM.
    private static func availableMemoryForModelLoad() -> UInt64 {
        #if os(macOS)
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
		var pageSizeValue: vm_size_t = 0
		guard host_page_size(mach_host_self(), &pageSizeValue) == KERN_SUCCESS else { return 0 }
		let pageSizeBytes = UInt64(pageSizeValue)
		let free = UInt64(stats.free_count) * pageSizeBytes
		let inactive = UInt64(stats.inactive_count) * pageSizeBytes
		let speculative = UInt64(stats.speculative_count) * pageSizeBytes
		let purgeable = UInt64(stats.purgeable_count) * pageSizeBytes
        return free + inactive + speculative + purgeable
        #else
        return UInt64(os_proc_available_memory())
        #endif
    }

    private func loadContainer(modelID modelId: String) async throws -> ModelContainer {
        let diskWriteSignpost = DiskWriteSignposts.begin(.mlxModelLoad)
        defer { DiskWriteSignposts.end(diskWriteSignpost) }
        guard MLXSwiftSettingsKeys.supportedModelId(modelId, forRAM: DeviceCapabilities.totalRAMInGB) == modelId,
              LocalMLXModels.isComplete(modelId) else {
            throw SummarizationError.configurationRequired(
                message: "Choose a downloaded model in On-Device AI settings."
            )
        }
        if let modelContainer, loadedModelId == modelId {
            return modelContainer
        }

        // Configure MLX's Metal buffer cache for iOS before first load
        configureMLXMemoryForIOS()

        // Clear any stale cached buffers from a previous load
        Memory.clearCache()

        // Check available memory before loading to avoid jetsam (OOM) kills
        let available = Self.availableMemoryForModelLoad()
        AppLog.shared.summarization("[MLXSwift] Available memory before load: \(available / 1_000_000) MB")
        let required = Self.minimumAvailableMemory(for: modelId)
        guard available >= required else {
            let availableMB = available / 1_000_000
            let requiredMB = required / 1_000_000
            AppLog.shared.summarization("[MLXSwift] Insufficient memory: \(availableMB) MB available, \(requiredMB) MB required", level: .error)
            throw SummarizationError.configurationRequired(
                message: "Not enough free memory to load the MLX model. Close other apps and try again. (\(availableMB) MB available, \(requiredMB) MB needed)"
            )
        }

        AppLog.shared.summarization("[MLXSwift] Loading model: \(modelId)")
        try MLXGPUAccess.current?.check()
        let container = try await LocalMLXModels.load(from: LocalMLXModels.directory(modelId))

        try MLXInterruption.checkTemperature()
        draft = nil
        #if os(macOS)
        if modelId == MLXSwiftSettingsKeys.macModelId, BonsaiDraft.requested, BonsaiDraft.isInstalled,
           Self.availableMemoryForModelLoad() >= 4_000_000_000 {
            do {
                draft = try BonsaiDraft.load(from: LocalMLXModels.directory(modelId))
            } catch {
                AppLog.shared.summarization("Draft unavailable, using standard decoding: \(error)", level: .error)
            }
        }
        #endif
        modelContainer = container
        loadedModelId = modelId

        let postLoad = Memory.snapshot()
        AppLog.shared.summarization(
            "[MLXSwift] Model loaded: \(modelId) — "
            + "active=\(postLoad.activeMemory / (1024*1024))MB, "
            + "cache=\(postLoad.cacheMemory / (1024*1024))MB, "
            + "peak=\(postLoad.peakMemory / (1024*1024))MB"
        )
        return container
    }

    // MARK: Configured Parameters

    private var configuredMaxTokens: Int {
        if UserDefaults.standard.object(forKey: MLXSwiftSettingsKeys.maxTokens) != nil {
            return UserDefaults.standard.integer(forKey: MLXSwiftSettingsKeys.maxTokens)
        }
        return MLXSwiftSettingsKeys.defaultMaxTokens
    }

    /// Bonsai 2 templates explicitly turn reasoning off unless Light thinking is selected.
    private func generationBudget(for configuredModelId: String, thinking: Bool) -> Int {
        if thinking {
            if MLXSwiftSettingsKeys.bonsai2IDs.contains(configuredModelId) {
                return max(8_192, configuredMaxTokens)
            }
            return configuredMaxTokens + Self.thinkingTokenAllowance
        }

        if MLXSwiftSettingsKeys.bonsai2IDs.contains(configuredModelId) { return configuredMaxTokens }
        return SummaryThinkingModelCatalog.completionTokenBudget(
            configured: configuredMaxTokens,
            modelName: configuredModelId,
            engine: .mlxSwift
        )
    }

    private var configuredModelId: String {
        UserDefaults.standard.string(forKey: MLXSwiftSettingsKeys.modelId)
            ?? MLXSwiftSettingsKeys.defaultModelId
    }

    private func thinkingRequested(for configuredModelId: String) -> Bool {
        guard draft == nil, SummaryThinkingLevel.current == .light else { return false }
        let profile = SummaryThinkingModelCatalog.profile(modelName: configuredModelId, engine: .mlxSwift)
        guard case .controllable(let transport) = profile.support else { return false }
        return transport == .mlx
    }
}

// MARK: Response Types

enum MLXSwiftResponseParser {
    static func parse(
        _ rawResponse: String,
        fallbackText: String
    ) -> SummarizationResult {
        let cleaned = stripThinking(from: rawResponse)
        if let data = extractJSONObject(from: cleaned).data(using: .utf8),
           let decoded = try? JSONDecoder().decode(CompleteResponse.self, from: data) {
            return decoded.toSummaryResult(fallbackText: fallbackText)
        }

        AppLog.shared.summarization("[MLXSwift] Could not parse structured JSON, using raw response as summary", level: .error)
        let fallbackSummary = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return SummarizationResult(
            summary: fallbackSummary.isEmpty ? "## Summary\n\nNo summary was generated." : fallbackSummary,
            tasks: [],
            reminders: [],
            titles: [],
            contentType: ContentAnalyzer.classifyContent(fallbackText)
        )
    }

    /// Parse Markdown-formatted response with ## sections into structured result.
    /// Falls back to JSON parsing, then raw text.
    static func parseMarkdown(
        _ rawResponse: String,
        fallbackText: String
    ) -> SummarizationResult {
        let cleaned = stripThinking(from: rawResponse)
        let contentType = ContentAnalyzer.classifyContent(fallbackText)

        // Split into sections by ## headers
        let sections = extractMarkdownSections(from: cleaned)

        // Extract summary: everything under "## Summary" (or the whole text if no sections found)
        let summary = sections["summary"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        // Extract tasks: bullet lines under "## Tasks"
        let tasks: [TaskItem] = extractBulletItems(from: sections["tasks"])
            .filter { MLXActionFilter.valid($0) }.map { text in
            TaskItem(
                text: text,
                priority: .medium,
                timeReference: nil,
                category: .general,
                confidence: 0.7
            )
        }

        // Extract reminders: bullet lines under "## Reminders"
        let reminders: [ReminderItem] = extractBulletItems(from: sections["reminders"])
            .filter { MLXActionFilter.valid($0) }.map { text in
            let timeRef = ReminderItem.TimeReference.fromReminderText(text)
            return ReminderItem(
                text: text,
                timeReference: timeRef,
                urgency: .later,
                confidence: 0.7
            )
        }

        // Extract titles: bullet lines under "## Suggested Titles"
        let titles: [TitleItem] = extractBulletItems(from: sections["titles"]).map { text in
            // Strip bold markers and quotes from title text
            let cleanTitle = text
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "\"", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return TitleItem(
                text: cleanTitle,
                confidence: 0.8,
                category: .general
            )
        }

        if summary.isEmpty {
            // No Markdown sections found — try JSON fallback
            return parse(cleaned, fallbackText: fallbackText)
        }

        return SummarizationResult(
            summary: summary,
            tasks: tasks,
            reminders: reminders,
            titles: titles,
            contentType: contentType
        )
    }

    /// Split Markdown text into named sections by ## headers.
    /// Returns lowercased section names mapped to their content.
    private static func extractMarkdownSections(from text: String) -> [String: String] {
        var sections: [String: String] = [:]
        var currentKey: String?
        var currentContent: [String] = []

        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("## ") {
                let header = line.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                // Normalize header names
                let key: String
                if header.contains("summary") {
                    key = "summary"
                } else if header.contains("task") {
                    key = "tasks"
                } else if header.contains("reminder") {
                    key = "reminders"
                } else if header.contains("title") {
                    key = "titles"
                } else if currentKey == "summary" {
                    // A heading of the summary's own, such as a custom prompt's
                    // "## Risks", stays part of the summary instead of being
                    // split off and dropped.
                    currentContent.append(line)
                    continue
                } else {
                    key = header
                }
                // Save previous section
                if let currentKey {
                    sections[currentKey] = currentContent.joined(separator: "\n")
                }
                currentKey = key
                currentContent = []
            } else {
                currentContent.append(line)
            }
        }
        // Save last section
        if let key = currentKey {
            sections[key] = currentContent.joined(separator: "\n")
        }

        return sections
    }

    /// Extract bullet-pointed items (lines starting with "- ") from a section.
    private static func extractBulletItems(from section: String?) -> [String] {
        guard let section, !section.isEmpty else { return [] }
        return section
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("- ") }
            .map { String($0.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static func stripThinking(from text: String) -> String {
        MLXSwiftResponseCleaner.stripThinking(from: text)
    }

    private static func extractJSONObject(from text: String) -> String {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.replacingOccurrences(of: #"^```(?:json)?\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
        cleaned = cleaned.replacingOccurrences(of: #"\s*```$"#, with: "", options: .regularExpression)

        guard let start = cleaned.firstIndex(of: "{"),
              let end = cleaned.lastIndex(of: "}"),
              start <= end else {
            return cleaned
        }

        return String(cleaned[start...end])
    }
}

private struct CompleteResponse: Decodable {
    var summary: String?
    var tasks: [TaskDTO]?
    var reminders: [ReminderDTO]?
    var titles: [TitleDTO]?
    var contentType: String?

    func toSummaryResult(fallbackText: String) -> SummarizationResult {
        let parsedContentType = ContentType(rawValue: contentType ?? "")
            ?? ContentAnalyzer.classifyContent(fallbackText)
        let parsedTasks = (tasks ?? []).compactMap { $0.toTaskItem() }.filter { MLXActionFilter.valid($0.text) }
        let parsedReminders = (reminders ?? []).compactMap { $0.toReminderItem() }
            .filter { MLXActionFilter.valid($0.text) }
        let parsedTitles = (titles ?? []).compactMap { $0.toTitleItem() }
        let trimmedSummary = (summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        return SummarizationResult(
            summary: trimmedSummary.isEmpty ? "## Summary\n\nNo summary was generated." : trimmedSummary,
            tasks: parsedTasks,
            reminders: parsedReminders,
            titles: parsedTitles,
            contentType: parsedContentType
        )
    }
}

private struct TaskDTO: Decodable {
    var text: String?
    var priority: String?
    var timeReference: String?
    var category: String?
    var confidence: Double?

    func toTaskItem() -> TaskItem? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }

        return TaskItem(
            text: text,
            priority: TaskItem.Priority(rawValue: priority ?? "") ?? .medium,
            timeReference: timeReference?.nilIfBlank,
            category: TaskItem.TaskCategory(rawValue: category ?? "") ?? .general,
            confidence: confidence ?? 0.7
        )
    }
}

private struct ReminderDTO: Decodable {
    var text: String?
    var timeReference: String?
    var urgency: String?
    var confidence: Double?

    func toReminderItem() -> ReminderItem? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }

        let timeText = timeReference?.nilIfBlank ?? ReminderItem.TimeReference.fromReminderText(text).displayText
        return ReminderItem(
            text: text,
            timeReference: ReminderItem.TimeReference.fromReminderText(timeText),
            urgency: ReminderItem.Urgency(rawValue: urgency ?? "") ?? .later,
            confidence: confidence ?? 0.7
        )
    }
}

private struct TitleDTO: Decodable {
    var text: String?
    var confidence: Double?
    var category: String?

    init(from decoder: Decoder) throws {
        if let singleValue = try? decoder.singleValueContainer(),
           let titleText = try? singleValue.decode(String.self) {
            self.text = titleText
            self.confidence = 0.7
            self.category = TitleItem.TitleCategory.general.rawValue
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decodeIfPresent(String.self, forKey: .text)
        self.confidence = try container.decodeIfPresent(Double.self, forKey: .confidence)
        self.category = try container.decodeIfPresent(String.self, forKey: .category)
    }

    private enum CodingKeys: String, CodingKey {
        case text
        case confidence
        case category
    }

    func toTitleItem() -> TitleItem? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }

        return TitleItem(
            text: text,
            confidence: confidence ?? 0.7,
            category: TitleItem.TitleCategory(rawValue: category ?? "") ?? .general
        )
    }
}

#endif

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

import Foundation
import CloudKit
import SwiftUI
import Network
import CoreData
import Synchronization

/// The upload plan predates a newly committed local removal. Its outbox entry
/// stays durable; the next pass must flush it before taking another snapshot.
struct CloudSyncLocalRemovalError: LocalizedError {
    var errorDescription: String? {
        "An item was removed during iCloud sync. Sync will retry with the deletion applied."
    }
}

// MARK: - Sync Status

enum SyncStatus: Equatable {
    case idle
    case syncing
    case completed
    case failed(String)

    var description: String {
        switch self {
        case .idle:
            return "Ready"
        case .syncing:
            return "Syncing..."
        case .completed:
            return "Synced"
        case .failed(let error):
            return "Failed: \(error)"
        }
    }

    var isError: Bool {
        if case .failed = self {
            return true
        }
        return false
    }
}

// MARK: - CloudKit Summary Record

struct CloudKitSummaryRecord {
    static let recordType = "CD_EnhancedSummary"
    static let schemaBootstrapRecordingName = "SchemaInit"
    static let schemaBootstrapAIMethod = "schema"

    // CloudKit record fields
    static let recordingIdField = "recordingId"
    static let transcriptIdField = "transcriptId"
    static let recordingURLField = "recordingURL"
    static let recordingNameField = "recordingName"
    static let recordingDateField = "recordingDate"
    static let summaryField = "summary"
    static let tasksField = "tasks"
    static let remindersField = "reminders"
    static let titlesField = "titles"
    static let contentTypeField = "contentType"
    static let aiMethodField = "aiMethod"
    static let generatedAtField = "generatedAt"
    static let versionField = "version"
    static let wordCountField = "wordCount"
    static let originalLengthField = "originalLength"
    static let compressionRatioField = "compressionRatio"
    static let confidenceField = "confidence"
    static let processingTimeField = "processingTime"
    static let deviceIdentifierField = "deviceIdentifier"
    static let lastModifiedField = "lastModified"
}

// MARK: - Conflict Resolution Strategy

enum ConflictResolutionStrategy {
    case newerWins          // Use the record with the most recent lastModified date
    case deviceWins         // Always prefer the local device's version
    case cloudWins          // Always prefer the cloud version
    case manual             // Present conflict to user for manual resolution
}

// MARK: - Sync Conflict

struct SyncConflict {
    let summaryId: UUID
    let localSummary: EnhancedSummaryData
    let cloudSummary: EnhancedSummaryData
    let conflictType: ConflictType

    enum ConflictType {
        case contentMismatch    // Different content for same recording
        case timestampMismatch  // Different modification times
        case deviceMismatch     // Modified on different devices
    }
}

struct CloudReviewItem: Identifiable, Equatable {
    let id: String
    let recordingId: UUID?
    let title: String
    let date: Date?
    let backupRecordNames: [String]
    let legacySummaryRecordNames: [String]
    let hasRecording: Bool
    let hasAudio: Bool
    let hasTranscript: Bool
    let hasSummary: Bool
    let sourceDeviceIdentifier: String?

    var contentsDescription: String {
        var parts: [String] = []
        if hasAudio {
            parts.append("audio")
        } else if hasRecording {
            parts.append("recording")
        }
        if hasTranscript {
            parts.append("transcript")
        }
        if hasSummary {
            parts.append("summary")
        }
        return parts.isEmpty ? "cloud records" : parts.joined(separator: ", ")
    }
}

enum CloudDeletionTargetKind: String, Equatable {
    case recording
    case transcript
    case summary
    /// The user deleted an imported item's temporary audio but kept the recording
    /// row and its summary. Unlike the other three this tombstones a *field*, not a
    /// row: applying it clears `recordingURL` and removes the local placeholder
    /// file, leaving the recording and summary intact.
    case importedAudio
}

struct CloudDeletionTarget: Equatable {
    let kind: CloudDeletionTargetKind
    let id: UUID
    let recordingId: UUID?
    let deletedAt: Date
}

// MARK: - Network Status

enum NetworkStatus: Sendable {
    case available
    case unavailable
    case limited

    var canSync: Bool {
        switch self {
        case .available:
            return true
        case .unavailable, .limited:
            return false
        }
    }
}

// MARK: - iCloud Storage Manager

private enum PendingCloudMutationReadError: LocalizedError {
    case storeUnavailable
    case legacyMigrationFailed
    case mutationIdentityMismatch

    var errorDescription: String? {
        switch self {
        case .storeUnavailable:
            return "The pending iCloud mutation store is unavailable."
        case .legacyMigrationFailed:
            return "The pending iCloud mutation migration did not complete."
        case .mutationIdentityMismatch:
            return "The pending iCloud mutation does not match the requested operation."
        }
    }
}

private enum PendingCloudMutationAcknowledgementError: LocalizedError {
    case persistenceFailed

    var errorDescription: String? {
        "The completed iCloud mutation could not be acknowledged locally."
    }
}

@MainActor
class iCloudStorageManager: ObservableObject {

    // MARK: - Shared Instance

    /// Single shared instance used across the entire app.
    /// All code should use `.shared` instead of creating new instances
    /// so that in-memory state (isManualCloudTransferInProgress, timers,
    /// sync queue, etc.) is consistent.
    static let shared: iCloudStorageManager = {
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" ||
                       ProcessInfo.processInfo.processName.contains("PreviewShell") ||
                       ProcessInfo.processInfo.arguments.contains("--enable-previews")
        if isPreview {
            return iCloudStorageManager.preview
        }
        return iCloudStorageManager()
    }()

    // Preview-safe instance for SwiftUI previews
    static let preview: iCloudStorageManager = {
        let manager = iCloudStorageManager()
        manager.isEnabled = false
        manager.syncStatus = .idle
        manager.networkStatus = .available
        return manager
    }()

    // MARK: - Properties

    @Published var isEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "iCloudSyncEnabled")
            if isEnabled {
                guard shouldUseRealCloudKit else { return }
                Task {
                    await enableiCloudSync()
                }
            } else {
                Task {
                    await disableiCloudSync()
                }
            }
        }
    }

    // MARK: - Sync Control Properties

    /// Controls whether to perform full sync on app startup (should only be true for new installs or user request)
    @Published var shouldPerformFullSyncOnStartup: Bool = false {
        didSet {
            UserDefaults.standard.set(shouldPerformFullSyncOnStartup, forKey: "shouldPerformFullSyncOnStartup")
        }
    }

    /// Tracks if this is a first install that might need iCloud data download
    private var isFirstInstall: Bool {
        return !UserDefaults.standard.bool(forKey: "hasCompletedInitialSetup")
    }

    /// Controls automatic sync behavior
    enum AutoSyncMode: String, CaseIterable {
        case disabled = "disabled"
        case changesOnly = "changesOnly"  // Only sync when summaries are modified (default)
        case periodic = "periodic"        // Sync all summaries periodically (legacy behavior)

        var description: String {
            switch self {
            case .disabled: return "Disabled"
            case .changesOnly: return "Changes Only"
            case .periodic: return "Full Periodic Sync"
            }
        }
    }

    /// Current auto-sync mode
    @Published var autoSyncMode: AutoSyncMode = .changesOnly {
        didSet {
            UserDefaults.standard.set(autoSyncMode.rawValue, forKey: "autoSyncMode")
        }
    }

    @Published var syncStatus: SyncStatus = .idle
    @Published var networkStatus: NetworkStatus = .available
    @Published var pendingSyncCount: Int = 0
    @Published var lastSyncDate: Date?
    @Published var pendingConflicts: [SyncConflict] = []
    @Published var lastMaintenanceMessage: String?
    @Published var isAutomaticReconcileRunning = false
    /// True while a transfer the user asked for is waiting for a sync already in
    /// progress. Its spinner used to be indistinguishable from work in flight, so a
    /// backup queued behind a slow routine pass read as a stalled one.
    @Published var isUserTransferWaitingForRunningSync = false
    @Published var pendingCloudReviewItems: [CloudReviewItem] = []
    @Published var isScanningCloudReviewItems = false
    @Published var cloudReviewError: String?

    // MARK: - Sync State Management

    /// Tracks which summaries are currently being synced to prevent duplicate syncs
    private var syncingSummaries: Set<UUID> = []

    /// Tracks recently synced summaries to prevent rapid re-syncing
    private var recentlySyncedSummaries: [UUID: Date] = [:]

    /// Minimum time between syncing the same summary (5 minutes)
    private let syncCooldownInterval: TimeInterval = 300

    /// Debounce timer for batch syncing
    private var syncDebounceTimer: Timer?

    /// Queue of summaries waiting to be synced
    private var pendingSyncQueue: [EnhancedSummaryData] = []

    /// Prevents periodic/queued sync work from competing with manual backup/restore operations.
    private var isManualCloudTransferInProgress = false
    private var isAutomaticCloudReconcileInProgress = false

    // MARK: - Auto-Backup

    /// Debounce timer for auto-backup after data changes
    private var autoBackupTimer: Timer?

    /// Delay before auto-backup fires after the last data change (2 minutes)
    /// Long enough to fold a burst of edits into one upload, short enough that a
    /// change is in the cloud before the user looks at another device.
    private let autoBackupDebounceInterval: TimeInterval = 3

    /// Minimum interval between auto-backups (15 minutes)
    private let autoBackupMinInterval: TimeInterval = 900

    /// Timestamp of the last completed auto-backup
    private var lastAutoBackupDate: Date? {
        get { UserDefaults.standard.object(forKey: "lastAutoBackupDate") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "lastAutoBackupDate") }
    }

    // MARK: - Deferred Retry

    /// Brings routine sync back after a server-requested backoff has expired.
    private var deferredSyncRetryTimer: Timer?

    /// When the armed retry is due, so a second deferral does not push it later.
    private(set) var deferredSyncRetryTarget: Date?

    /// Fire a little after the window rather than exactly on it: a timer that
    /// lands a fraction early is refused by the same gate and buys nothing.
    private let deferredSyncRetryLeeway: TimeInterval = 5

    /// How long to wait before looking again when the window opened while the
    /// device was offline. Nothing else brings the retry back, so it re-arms
    /// rather than being dropped.
    private let deferredSyncRetryOfflineInterval: TimeInterval = 60

    // MARK: - Private Properties

    private static let sharedContainerIdentifier = "iCloud.Bison-Networking.BisonNotes-AI"
    private var container: CKContainer?
    private var database: CKDatabase?
    private let deviceIdentifier: String
    private var syncTimer: Timer?
    private var networkMonitor: NetworkMonitor?
    private var isInitialized = false
    /// The outbox follows the persistent store used by the current app
    /// coordinator. Production uses the shared view context; injected test
    /// coordinators can point a manager at their temporary SQLite/in-memory store
    /// before a flush begins.
    private var pendingMutationContext: NSManagedObjectContext =
        PersistenceController.shared.container.viewContext
    /// Sibling of `pendingMutationContext` on the same store, used for every
    /// standalone outbox read and write so queue bookkeeping never saves or rolls
    /// back the shared view context. Rebuilt whenever the binding changes.
    private lazy var outboxContext: NSManagedObjectContext? =
        PendingCloudMutationStore.makeIsolatedContext(basedOn: pendingMutationContext)
    /// Prevents a single recording/signature from spamming the maintenance status
    /// when a run is repeatedly deferred until the volume has room.
    private var reportedStagingCapacityShortages: Set<String> = []
    private let performanceOptimizer = PerformanceOptimizer.shared

    // Configuration
    private let conflictResolutionStrategy: ConflictResolutionStrategy = .newerWins
    private let maxRetryAttempts = 3
    private let retryDelay: TimeInterval = 2.0

    // Error tracking
    @Published var lastError: String?

    private static func sharedCloudKitContainer() -> CKContainer {
        CKContainer(identifier: sharedContainerIdentifier)
    }

    // MARK: - Sync Engine

    /// Every CloudKit request the sync legs make goes through these four objects.
    /// Tests inject a scripted transport, a manual clock, and a sleeper that does
    /// not wait, so batching, retries, manifest conflicts, and phase order can be
    /// proved without a network or a deployed schema.
    private let injectedTransport: (any CloudKitTransport)?
    private let syncClock: any CloudSyncClock
    private let syncSleeper: any CloudSyncSleeper
    private let syncPreferences: any CloudSyncPreferencesStore
    private let syncMetricsSink: (any CloudSyncMetricsSink)?

    private var shouldUseRealCloudKit: Bool {
        injectedTransport == nil &&
            !ProcessInfo.processInfo.arguments.contains("--disable-cloud-services")
    }

    private var cachedTransport: (any CloudKitTransport)?
    private var cachedExecutor: CloudKitBatchExecutor?
    private var cachedContentIndexCoordinator: CloudContentIndexCoordinator?

    /// Serializes every CloudKit operation. Requests that arrive mid-run join it or
    /// collapse into one follow-up instead of stacking up behind each other.
    let operationCoordinator = CloudSyncOperationCoordinator()

    /// The metrics recorder for the run in progress, when there is one.
    private var activeRunRecorder: CloudSyncRunRecorder?

    var cloudTransport: any CloudKitTransport {
        if let injectedTransport { return injectedTransport }
        if let cachedTransport { return cachedTransport }
        let transport = CKDatabaseCloudKitTransport(container: Self.sharedCloudKitContainer())
        cachedTransport = transport
        return transport
    }

    var cloudExecutor: CloudKitBatchExecutor {
        if let cachedExecutor { return cachedExecutor }
        let executor = CloudKitBatchExecutor(
            transport: cloudTransport,
            sleeper: syncSleeper,
            clock: syncClock,
            preferences: syncPreferences
        )
        cachedExecutor = executor
        return executor
    }

    var contentIndexCoordinator: CloudContentIndexCoordinator {
        if let cachedContentIndexCoordinator { return cachedContentIndexCoordinator }
        let coordinator = CloudContentIndexCoordinator(
            executor: cloudExecutor,
            configuration: Self.contentIndexConfiguration,
            deviceIdentifier: deviceIdentifier,
            clock: syncClock
        )
        cachedContentIndexCoordinator = coordinator
        return coordinator
    }

    /// Builds the per-run staging area audio assets are copied into. Injectable so
    /// a failure to stage — a full or unwritable temporary directory — can be
    /// exercised without arranging one on the test machine.
    private var assetStagingFactory: @MainActor (String) -> any CloudAssetStaging

    #if DEBUG
    private var restoredAudioFileManagerForTesting: FileManager?
    private var pendingMutationSaveFailureForTesting: (any Error)?

    func setRestoredAudioFileManagerForTesting(_ fileManager: FileManager?) {
        restoredAudioFileManagerForTesting = fileManager
    }

    /// Fails only the isolated outbox save used by E's acknowledgement tests.
    /// The production path never sets this seam.
    func setPendingMutationSaveFailureForTesting(_ error: (any Error)?) {
        pendingMutationSaveFailureForTesting = error
    }
    #endif

    #if DEBUG
    func setAssetStagingFactoryForTesting(_ factory: @escaping @MainActor (String) -> any CloudAssetStaging) {
        assetStagingFactory = factory
    }
    #endif

    func recordMetrics(fetch outcome: CloudKitFetchOutcome) {
        activeRunRecorder?.add(fetch: outcome)
    }

    func recordMetrics(modify outcome: CloudKitModifyOutcome) {
        activeRunRecorder?.add(modify: outcome)
    }

    init(
        transport: (any CloudKitTransport)? = nil,
        clock: any CloudSyncClock = SystemCloudSyncClock(),
        sleeper: any CloudSyncSleeper = SystemCloudSyncSleeper(),
        preferences: any CloudSyncPreferencesStore = UserDefaultsCloudSyncPreferencesStore(),
        metricsSink: (any CloudSyncMetricsSink)? = CloudSyncLogMetricsSink(),
        assetStagingFactory: @escaping @MainActor (String) -> any CloudAssetStaging = {
            TemporaryDirectoryAssetStaging(runIdentifier: $0)
        }
    ) {
        self.injectedTransport = transport
        self.syncClock = clock
        self.syncSleeper = sleeper
        self.syncPreferences = preferences
        self.syncMetricsSink = metricsSink
        self.assetStagingFactory = assetStagingFactory
        self.deviceIdentifier = PlatformDevice.vendorIdentifier

        // Load saved settings
        self.isEnabled = UserDefaults.standard.bool(forKey: "iCloudSyncEnabled")
        self.shouldPerformFullSyncOnStartup = UserDefaults.standard.bool(forKey: "shouldPerformFullSyncOnStartup")

        // Load auto-sync mode (default to changesOnly for existing users)
        if let autoSyncModeString = UserDefaults.standard.string(forKey: "autoSyncMode"),
           let loadedAutoSyncMode = AutoSyncMode(rawValue: autoSyncModeString) {
            self.autoSyncMode = loadedAutoSyncMode
        } else {
            self.autoSyncMode = .changesOnly
        }

        // Load last sync date
        if let lastSyncTimestamp = UserDefaults.standard.object(forKey: "lastSyncDate") as? Date {
            self.lastSyncDate = lastSyncTimestamp
        }

        _ = PendingCloudMutationStore.migrateLegacyQueuesIfNeeded(in: pendingMutationContext)

        // Check if we're in a preview environment
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" ||
                       ProcessInfo.processInfo.processName.contains("PreviewShell") ||
                       ProcessInfo.processInfo.arguments.contains("--enable-previews")
        if isPreview {
            return
        }

        // Defer CloudKit initialization to avoid crashes during view setup.
        // Do not create a CloudKit container when sync is disabled; the
        // unsigned UI-test host also intentionally passes this argument
        // without an iCloud entitlement. Enabling sync later still performs
        // initialization through enableiCloudSync().
        if isEnabled && shouldUseRealCloudKit {
            Task {
                await initializeCloudKit()
            }
        }

        // Enable performance tracking for iCloud operations
        EnhancedLogger.shared.enablePerformanceTracking(true)
    }

    /// Registered once per process; the observer outlives every manager instance
    /// and holds no reference to one, so there is nothing to tear down.
    private static var isObservingAccountChangesForLegacySummaryMemo = false

    private static func observeAccountChangesForLegacySummaryMemo() {
        guard !isObservingAccountChangesForLegacySummaryMemo else { return }
        isObservingAccountChangesForLegacySummaryMemo = true
        NotificationCenter.default.addObserver(
            forName: .CKAccountChanged,
            object: nil,
            queue: nil
        ) { _ in
            setLegacySummaryRecordsKnownAbsent(false)
        }
    }

    private func initializeCloudKit() async {
        guard !isInitialized else { return }

        // Skip CloudKit initialization in preview environments
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" ||
                       ProcessInfo.processInfo.processName.contains("PreviewShell") ||
                       ProcessInfo.processInfo.arguments.contains("--enable-previews")
        if isPreview {
            return
        }

        // The legacy-summary absence memo is a device-wide key that describes one
        // account, so it has to be dropped whenever the signed-in account can have
        // changed. Clearing it here covers a switch made while the app was not
        // running; the observer covers one made while it is.
        Self.setLegacySummaryRecordsKnownAbsent(false)
        Self.observeAccountChangesForLegacySummaryMemo()

        // Initialize CloudKit components safely
        self.container = Self.sharedCloudKitContainer()
        self.database = container?.privateCloudDatabase

        // Verify CloudKit components were initialized
        guard container != nil, database != nil else {
            let error = NSError(domain: "iCloudStorageManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to initialize CloudKit components"])
            EnhancedLogger.shared.logiCloudSyncError("CloudKit Initialization", error: error)
            await updateSyncStatus(.failed("CloudKit initialization failed"))
            return
        }

        // Set up network monitoring
        setupNetworkMonitoring()

        // Set up periodic sync if enabled
        if isEnabled {
            setupPeriodicSync()
        }

        isInitialized = true

    }

    // MARK: - Public Interface

    func enableiCloudSync() async {
        EnhancedLogger.shared.logiCloudSyncStart("Enable iCloud Sync")

        // Ensure CloudKit is initialized
        if !isInitialized {
            await initializeCloudKit()
        }

        guard let container = container else {
            let error = NSError(domain: "iCloudStorageManager", code: 2, userInfo: [NSLocalizedDescriptionKey: "CloudKit not initialized"])
            EnhancedLogger.shared.logiCloudSyncError("Enable iCloud Sync", error: error)
            await updateSyncStatus(.failed("CloudKit not initialized"))
            return
        }

        do {
            // Check CloudKit availability
            let accountStatus = try await container.accountStatus()
            guard accountStatus == .available else {
                let error = NSError(domain: "iCloudStorageManager", code: 3, userInfo: [NSLocalizedDescriptionKey: "iCloud account not available"])
                EnhancedLogger.shared.logiCloudSyncError("Enable iCloud Sync", error: error)
                await updateSyncStatus(.failed("iCloud account not available"))
                return
            }

            // Note: userDiscoverability permission is deprecated in iOS 17.0 and not needed for private database operations
            EnhancedLogger.shared.logiCloudSync("CloudKit account available, proceeding with setup", level: .info)

            // Set up CloudKit schema if needed
            await setupCloudKitSchema()

            // Start periodic sync
            setupPeriodicSync()

            // Only perform full sync if explicitly requested or first install
            if shouldPerformFullSyncOnStartup || isFirstInstall {
                AppLog.shared.iCloudSync("Performing initial full sync (first install: \(isFirstInstall), requested: \(shouldPerformFullSyncOnStartup))")
                do {
                    try await performOneTimeFullSync()
                } catch {
                    AppLog.shared.iCloudSync("Initial full sync failed: \(error.localizedDescription)", level: .error)
                    // Don't fail the entire enablement process
                }
            } else {
            }

            await updateSyncStatus(.completed)
            EnhancedLogger.shared.logiCloudSyncComplete("Enable iCloud Sync", itemCount: 0)

        } catch {
            EnhancedLogger.shared.logiCloudSyncError("Enable iCloud Sync", error: error)
            await updateSyncStatus(.failed(error.localizedDescription))
            await MainActor.run {
                self.isEnabled = false
            }
        }
    }

    func disableiCloudSync() async {
        AppLog.shared.iCloudSync("Disabling iCloud sync")

        // Stop periodic sync
        syncTimer?.invalidate()
        syncTimer = nil
        cancelDeferredSyncRetry()

        await updateSyncStatus(.idle)
        AppLog.shared.iCloudSync("iCloud sync disabled")
    }

    func syncSummary(_ summary: EnhancedSummaryData) async throws {
        guard isEnabled else {
            AppLog.shared.iCloudSync("iCloud sync is disabled, skipping summary sync", level: .debug)
            return
        }

        guard !isCloudSyncDisabled(for: summary) else {
            AppLog.shared.iCloudSync("Summary belongs to a recording marked Keep on This Device, skipping iCloud sync", level: .debug)
            return
        }

        // Check if this summary is already being synced
        if syncingSummaries.contains(summary.id) {
            AppLog.shared.iCloudSync("Summary already being synced, skipping", level: .debug)
            return
        }

        // Check if this summary was recently synced
        if let lastSync = recentlySyncedSummaries[summary.id],
           Date().timeIntervalSince(lastSync) < syncCooldownInterval {
            let timeSince = Int(Date().timeIntervalSince(lastSync))
            AppLog.shared.iCloudSync("Summary recently synced (\(timeSince)s ago), skipping", level: .debug)
            return
        }

        // Add to pending queue and schedule batch sync
        pendingSyncQueue.append(summary)
        scheduleBatchSync()

        AppLog.shared.iCloudSync("Queued summary for batch sync (queue size: \(pendingSyncQueue.count))", level: .debug)
    }

    /// Schedules a batch sync operation with debouncing
    private func scheduleBatchSync() {
        // Cancel existing timer
        syncDebounceTimer?.invalidate()

        // Schedule new timer
        syncDebounceTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            Task {
                await self?.performBatchSync()
            }
        }
    }

    /// Performs batch sync of queued summaries.
    ///
    /// The whole queue is prepared in memory and saved in one batched request. The
    /// previous shape — one save per summary, a half-second sleep between each, and
    /// a fixed thirty-second wait before the next batch — spent almost all of its
    /// time asleep rather than transferring.
    private func performBatchSync() async {
        pendingSyncQueue.removeAll { isCloudSyncDisabled(for: $0) }
        guard !pendingSyncQueue.isEmpty else { return }

        let batch = pendingSyncQueue
        pendingSyncQueue.removeAll()

        AppLog.shared.iCloudSync("Starting batch sync of \(batch.count) summaries", level: .debug)

        await updateSyncStatus(.syncing)
        await MainActor.run {
            self.pendingSyncCount = batch.count
        }

        for summary in batch {
            syncingSummaries.insert(summary.id)
        }
        defer {
            for summary in batch {
                syncingSummaries.remove(summary.id)
            }
        }

        do {
            var syncedCount = 0
            // An erase can be enumerating and deleting CD_EnhancedSummary records
            // right now. Writing outside the coordinator let this batch save one
            // back afterwards, with the erase still reporting success.
            try await operationCoordinator.submit(
                intent: .seedFromThisDevice,
                allowJoiningRunningOperation: false,
                coalescesWithEquivalentRequests: false
            ) { [weak self] in
                guard let self else { return }
                syncedCount = try await self.uploadLegacySummaryRecords(batch)
            }
            for summary in batch {
                recentlySyncedSummaries[summary.id] = Date()
            }
            await updateSyncStatus(.completed)
            await MainActor.run {
                self.pendingSyncCount = 0
                self.lastSyncDate = Date()
                UserDefaults.standard.set(self.lastSyncDate, forKey: "lastSyncDate")
            }
            AppLog.shared.iCloudSync("Successfully synced batch: \(syncedCount) summaries")
        } catch {
            // The queue was drained before the upload; without this the whole batch
            // is gone and those summaries are never sent again.
            let stillQueuedIds = Set(pendingSyncQueue.map(\.id))
            pendingSyncQueue.insert(
                contentsOf: batch.filter { !stillQueuedIds.contains($0.id) },
                at: 0
            )
            await updateSyncStatus(.failed(error.localizedDescription))
            await MainActor.run {
                self.pendingSyncCount = self.pendingSyncQueue.count
            }
            AppLog.shared.iCloudSync(
                "Batch sync failed, returning \(batch.count) summaries to the queue: \(error.localizedDescription)",
                level: .error
            )
        }

        // Anything queued while this batch was in flight goes out on the next
        // debounce rather than after a fixed delay.
        if !pendingSyncQueue.isEmpty {
            scheduleBatchSync()
        }
    }

    /// Uploads legacy `CD_EnhancedSummary` records in batches, refusing to write
    /// anything a durable deletion has claimed.
    ///
    /// Returns how many summaries were written.
    @discardableResult
    private func uploadLegacySummaryRecords(_ summaries: [EnhancedSummaryData]) async throws -> Int {
        if !isInitialized {
            await initializeCloudKit()
        }
        guard networkStatus.canSync else {
            throw NSError(
                domain: "iCloudStorageManager",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Network unavailable"]
            )
        }
        guard !summaries.isEmpty else { return 0 }

        // This path is the only thing that can put a legacy record back in the
        // account, so the remembered absence stops being true the moment it runs.
        Self.setLegacySummaryRecordsKnownAbsent(false)

        // A summary can already be queued when the user deletes it. Both sources
        // are authoritative reads: a failed cloud tombstone read or outbox read
        // must stop this publisher rather than look like "nothing is deleted".
        let deletionTargets = try await fetchDeletionTargets()
        let pendingMutations = try readPendingCloudMutations()
        let pendingRecordingIds = Set(
            pendingMutations.filter { $0.kind == .recordingDeletion }.map(\.targetId)
        )
        let pendingSummaryIds = Set(
            pendingMutations.filter { $0.kind == .summaryRemoval }.map(\.targetId)
        )
        let pendingTranscriptIds = Set(
            pendingMutations.filter { $0.kind == .transcriptRemoval }.map(\.targetId)
        )

        var summariesToSync: [EnhancedSummaryData] = []
        for summary in summaries {
            if pendingSummaryIds.contains(summary.id) || deletionTargets.summaries.contains(summary.id) {
                continue
            }
            if let recordingId = summary.recordingId,
               pendingRecordingIds.contains(recordingId) || deletionTargets.recordings.contains(recordingId) {
                continue
            }
            if let transcriptId = summary.transcriptId,
               pendingTranscriptIds.contains(transcriptId) || deletionTargets.transcripts.contains(transcriptId) {
                summariesToSync.append(summaryByClearingTranscript(summary))
            } else {
                summariesToSync.append(summary)
            }
        }
        guard !summariesToSync.isEmpty else { return 0 }

        let recordIDs = summariesToSync.map { CKRecord.ID(recordName: $0.id.uuidString) }
        let fetchOutcome = try await cloudExecutor.fetch(recordIDs)
        recordMetrics(fetch: fetchOutcome)
        // Only a record CloudKit says is absent may be created fresh. Reading a
        // failed or deferred fetch as "not there" builds a new record over the top
        // of the server's copy.
        try fetchOutcome.throwIfIncomplete()

        var recordsToSave: [CKRecord] = []
        for summary in summariesToSync {
            let recordID = CKRecord.ID(recordName: summary.id.uuidString)
            if let existing = fetchOutcome.records[recordID] {
                updateCloudKitRecord(existing, from: summary)
                recordsToSave.append(existing)
            } else {
                recordsToSave.append(try createCloudKitRecord(from: summary))
            }
        }

        do {
            try await saveBackupRecords(recordsToSave)
        } catch let error as CKError where error.code == .unknownItem || error.code == .invalidArguments {
            // The legacy record type has never been created in this environment.
            AppLog.shared.iCloudSync("Legacy summary schema missing, creating it and retrying", level: .error)
            await setupCloudKitSchema()
            try await saveBackupRecords(recordsToSave)
        }

        return recordsToSave.count
    }

    private func summaryByClearingTranscript(_ summary: EnhancedSummaryData) -> EnhancedSummaryData {
        EnhancedSummaryData(
            id: summary.id,
            recordingId: summary.recordingId,
            transcriptId: nil,
            recordingURL: summary.recordingURL,
            recordingName: summary.recordingName,
            recordingDate: summary.recordingDate,
            summary: summary.summary,
            tasks: summary.tasks,
            reminders: summary.reminders,
            titles: summary.titles,
            attachments: summary.attachments,
            userNotes: summary.userNotes,
            contentType: summary.contentType,
            aiEngine: summary.aiEngine,
            aiModel: summary.aiModel,
            promptTemplate: summary.promptTemplate,
            originalLength: summary.originalLength,
            processingTime: summary.processingTime,
            generatedAt: summary.generatedAt,
            version: summary.version,
            wordCount: summary.wordCount,
            compressionRatio: summary.compressionRatio,
            confidence: summary.confidence
        )
    }

    func syncAllSummaries(_ summaries: [EnhancedSummaryData]) async throws {
        guard isEnabled else {
            AppLog.shared.iCloudSync("iCloud sync is disabled, skipping batch sync", level: .debug)
            return
        }
        let syncableSummaries = summaries.filter { !isCloudSyncDisabled(for: $0) }

        await updateSyncStatus(.syncing)
        await MainActor.run {
            self.pendingSyncCount = syncableSummaries.count
        }

        AppLog.shared.iCloudSync("Starting batch sync of \(syncableSummaries.count) summaries", level: .debug)

        do {
            var syncedCount = 0
            try await operationCoordinator.submit(
                intent: .seedFromThisDevice,
                allowJoiningRunningOperation: false,
                coalescesWithEquivalentRequests: false
            ) { [weak self] in
                guard let self else { return }
                syncedCount = try await self.uploadLegacySummaryRecords(syncableSummaries)
            }
            await updateSyncStatus(.completed)
            AppLog.shared.iCloudSync("Successfully synced all \(syncedCount) summaries")
        } catch {
            await updateSyncStatus(.failed(error.localizedDescription))
            AppLog.shared.iCloudSync(
                "Batch sync failed: \(error.localizedDescription)",
                level: .error
            )
        }

        await MainActor.run {
            self.pendingSyncCount = 0
        }
    }

    /// Convenience wrapper that loads all locally stored summaries and syncs them
    /// This should only be called manually or during initial setup
    func syncAllSummaries() async throws {
        AppLog.shared.iCloudSync("Manual full sync requested")
        // Core Data is the authoritative local summary store. SummaryManager only exposes
        // this read-through for callers that do not already have an AppDataCoordinator.
        let allSummaries = try SummaryManager.shared.getAuthoritativeSummaryData()
        try await syncAllSummaries(allSummaries)
    }

    /// Performs a one-time full sync for new installations or user request
    func performOneTimeFullSync() async throws {
        AppLog.shared.iCloudSync("Performing one-time full sync")
        try await syncAllSummaries()

        // Mark that initial setup is complete
        await MainActor.run {
            UserDefaults.standard.set(true, forKey: "hasCompletedInitialSetup")
            self.shouldPerformFullSyncOnStartup = false
        }
    }

    /// Checks if the user needs to be prompted for iCloud data download on first install
    func shouldPromptForInitialCloudDownload() -> Bool {
        return isFirstInstall && isEnabled
    }

    func deleteSummaryFromiCloud(_ summaryId: UUID) async throws {
        try await removeSummaryContentFromiCloud(summaryId: summaryId)
    }

    func fetchSummariesFromiCloud(forRecovery: Bool = false) async throws -> [EnhancedSummaryData] {
        guard forRecovery || isEnabled else {
            AppLog.shared.iCloudSync("iCloud sync is disabled, returning empty array", level: .debug)
            return []
        }

        // Ensure CloudKit is initialized
        if !isInitialized {
            await initializeCloudKit()
        }

        guard let database = database else {
            throw NSError(domain: "iCloudStorageManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "CloudKit not initialized"])
        }

        guard networkStatus.canSync else {
            AppLog.shared.iCloudSync("Network unavailable, cannot fetch from iCloud", level: .error)
            throw NSError(domain: "iCloudStorageManager", code: 2, userInfo: [NSLocalizedDescriptionKey: "Network unavailable"])
        }

        AppLog.shared.iCloudSync("Fetching summaries from iCloud")

        let query = CKQuery(recordType: CloudKitSummaryRecord.recordType, predicate: NSPredicate(value: true))
        // Note: Removed sortDescriptors to avoid CloudKit queryable field issues
        // CloudKit fields need to be explicitly marked as sortable in the schema

        var retryCount = 0

        while retryCount < maxRetryAttempts {
            do {
                let (matchResults, _) = try await database.records(matching: query)

                var summaries: [EnhancedSummaryData] = []

                for (_, result) in matchResults {
                    switch result {
                    case .success(let record):
                        if let summary = try? createEnhancedSummaryData(from: record) {
                            summaries.append(summary)
                        }
                    case .failure(let error):
                        AppLog.shared.iCloudSync("Failed to process record: \(error.localizedDescription)", level: .error)
                    }
                }

                let deletionTargets = try await fetchDeletionTargets()
                summaries = filterDeletedSummaryData(summaries, deletionTargets: deletionTargets)
                AppLog.shared.iCloudSync("Fetched \(summaries.count) summaries from iCloud", level: .debug)
                return summaries

            } catch {
                retryCount += 1

                if let ckError = error as? CKError {
                    if ckError.code == .unknownItem || ckError.localizedDescription.contains("record type") {
                        await setupCloudKitSchema()
                        return []
                    } else if ckError.isRetryable && retryCount < maxRetryAttempts {
                        AppLog.shared.iCloudSync("Retryable error fetching from iCloud, attempt \(retryCount)/\(maxRetryAttempts): \(ckError.localizedDescription)", level: .error)
                        try await syncSleeper.sleep(seconds: ckError.suggestedRetryAfterSeconds ?? retryDelay)
                        continue
                    } else {
                        AppLog.shared.iCloudSync("Failed to fetch summaries from iCloud after \(retryCount) attempts: \(error.localizedDescription)", level: .error)
                        throw error
                    }
                } else {
                    AppLog.shared.iCloudSync("Failed to fetch summaries from iCloud after \(retryCount) attempts: \(error.localizedDescription)", level: .error)
                    throw error
                }
            }
        }

        // This should never be reached, but just in case
        throw NSError(domain: "iCloudStorageManager", code: 3, userInfo: [NSLocalizedDescriptionKey: "Max retry attempts exceeded"])
    }

    func performBidirectionalSync(localSummaries: [EnhancedSummaryData]) async throws {
        guard isEnabled && networkStatus.canSync else {
            AppLog.shared.iCloudSync("Cannot perform bidirectional sync - disabled or network unavailable", level: .error)
            return
        }

        await updateSyncStatus(.syncing)

        do {
            // Fetch all summaries from iCloud
            let cloudSummaries = try await fetchSummariesFromiCloud()

            // Create lookup dictionaries
            let syncableLocalSummaries = localSummaries.filter { !isCloudSyncDisabled(for: $0) }
            let localLookup = Dictionary(uniqueKeysWithValues: syncableLocalSummaries.map { ($0.id, $0) })
            let cloudLookup = Dictionary(uniqueKeysWithValues: cloudSummaries.map { ($0.id, $0) })

            var syncedCount = 0
            var conflictCount = 0

            // Process local summaries
            for localSummary in syncableLocalSummaries {
                if let cloudSummary = cloudLookup[localSummary.id] {
                    // Summary exists in both - check for conflicts
                    if localSummary.summary != cloudSummary.summary ||
                       localSummary.tasks != cloudSummary.tasks ||
                       localSummary.reminders != cloudSummary.reminders {

                        if let resolved = try await handleSyncConflict(localSummary: localSummary, cloudRecord: try createCloudKitRecord(from: cloudSummary)) {
                            try await syncSummary(resolved)
                            syncedCount += 1
                        } else {
                            conflictCount += 1
                        }
                    }
                } else {
                    // Local summary not in cloud - upload it
                    try await syncSummary(localSummary)
                    syncedCount += 1
                }
            }

            // Process cloud-only summaries (download them)
            for cloudSummary in cloudSummaries {
                if localLookup[cloudSummary.id] == nil {
                    // Cloud summary not local - would need to notify SummaryManager
                    // For now, just log it
                    AppLog.shared.iCloudSync("Found cloud-only summary", level: .debug)
                }
            }

            if conflictCount == 0 {
                await updateSyncStatus(.completed)
                AppLog.shared.iCloudSync("Bidirectional sync completed: \(syncedCount) synced")
            } else {
                await updateSyncStatus(.failed("Synced \(syncedCount), \(conflictCount) conflicts pending"))
                AppLog.shared.iCloudSync("Bidirectional sync completed with conflicts: \(syncedCount) synced, \(conflictCount) conflicts", level: .error)
            }

        } catch {
            await updateSyncStatus(.failed(error.localizedDescription))
            throw error
        }
    }

    func getSyncStatus() -> SyncStatus {
        return syncStatus
    }

    // MARK: - Cloud Management Functions

    /// Downloads all summaries from iCloud and imports them locally
    func downloadSummariesFromCloud(appCoordinator: AppDataCoordinator, forRecovery: Bool = false) async throws -> Int {
        guard forRecovery || isEnabled, let _ = database else {
            throw NSError(domain: "iCloudStorageManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "iCloud sync not enabled or CloudKit not initialized"])
        }

        await updateSyncStatus(.syncing)

        do {
            AppLog.shared.iCloudSync("Starting download process (forRecovery: \(forRecovery))")

            // Use the recovery-aware fetch method if this is for recovery, otherwise use the comprehensive method
            let cloudSummaries = forRecovery ?
                try await fetchSummariesFromiCloud(forRecovery: true) :
                try await fetchAllSummariesUsingRecordOperation(appCoordinator: appCoordinator)

            AppLog.shared.iCloudSync("Found \(cloudSummaries.count) summaries in iCloud", level: .debug)

            // Get local summary IDs from Core Data for comparison
            let localSummaries = try appCoordinator.coreDataManager.getAllSummaries()
            let localSummaryIds = Set(localSummaries.compactMap { $0.id })

            AppLog.shared.iCloudSync("Found \(localSummaries.count) local summaries", level: .debug)

            // Find cloud-only summaries
            let cloudOnlySummaries = cloudSummaries.filter { !localSummaryIds.contains($0.id) }

            AppLog.shared.iCloudSync("Found \(cloudOnlySummaries.count) cloud summaries to download", level: .debug)

            var downloadedCount = 0
            for cloudSummary in cloudOnlySummaries {
                do {
                    // Try to create Core Data summary entry
                    let didPersist = try await createCoreDataSummary(from: cloudSummary, appCoordinator: appCoordinator)
                    if didPersist {
                        downloadedCount += 1
                        AppLog.shared.iCloudSync("Downloaded cloud summary", level: .debug)
                    }
                } catch {
                    AppLog.shared.iCloudSync("Failed to create Core Data entry for cloud summary: \(error.localizedDescription)", level: .error)
                }
            }

            await updateSyncStatus(.completed)
            AppLog.shared.iCloudSync("Downloaded \(downloadedCount) summaries from iCloud")
            return downloadedCount

        } catch {
            await updateSyncStatus(.failed(error.localizedDescription))
            throw error
        }
    }

    func fetchAllSummariesFromCloud() async throws -> [EnhancedSummaryData] {
        guard let database = database else { return [] }
        return try await fetchAllSummariesFromCloud(using: database)
    }

    /// Fetches all summary-sync records using the provided database.
    /// Use this overload in the restore path where `self.database` may not
    /// yet be initialized (fresh app session on a new device).
    /// Follows pagination cursors to ensure all pages are fetched.
    func fetchAllSummariesFromCloud(using database: CKDatabase) async throws -> [EnhancedSummaryData] {
        let query = CKQuery(recordType: CloudKitSummaryRecord.recordType, predicate: NSPredicate(value: true))
        var summaries: [EnhancedSummaryData] = []

        // Fetch first page
        let (firstResults, firstCursor) = try await database.records(matching: query)
        processSummaryMatchResults(firstResults, into: &summaries)

        // Follow pagination cursors for remaining pages
        var cursor = firstCursor
        while let activeCursor = cursor {
            let (pageResults, nextCursor) = try await database.records(continuingMatchFrom: activeCursor)
            processSummaryMatchResults(pageResults, into: &summaries)
            cursor = nextCursor
        }

        let deletionTargets = try await fetchDeletionTargets()
        return filterDeletedSummaryData(summaries, deletionTargets: deletionTargets)
    }

    /// Decodes match results into EnhancedSummaryData, appending to the provided array.
    private func processSummaryMatchResults(
        _ matchResults: [(CKRecord.ID, Result<CKRecord, Error>)],
        into summaries: inout [EnhancedSummaryData]
    ) {
        for (_, result) in matchResults {
            switch result {
            case .success(let record):
                do {
                    let summary = try createEnhancedSummaryData(from: record)
                    summaries.append(summary)
                } catch {
                    AppLog.shared.iCloudSync("Failed to decode cloud summary: \(error.localizedDescription)", level: .error)
                }
            case .failure(let error):
                AppLog.shared.iCloudSync("Failed to fetch cloud summary record: \(error.localizedDescription)", level: .error)
            }
        }
    }

    private func filterDeletedSummaryData(
        _ summaries: [EnhancedSummaryData],
        deletionTargets: CloudDeletionTargets?
    ) -> [EnhancedSummaryData] {
        guard let deletionTargets else { return summaries }

        return summaries.compactMap { summary in
            guard !deletionTargets.summaries.contains(summary.id) else {
                return nil
            }
            if let recordingId = summary.recordingId,
               deletionTargets.recordings.contains(recordingId) {
                return nil
            }
            if let transcriptId = summary.transcriptId,
               deletionTargets.transcripts.contains(transcriptId) {
                return summaryByClearingTranscript(summary)
            }
            return summary
        }
    }

    /// Uses record discovery approach to avoid schema requirements entirely
    /// 
    /// CURRENT STATUS: CloudKit schema has 'recordName' field not marked as queryable,
    /// which prevents all query-based approaches from working. This method uses
    /// alternative approaches to find records:
    /// 
    /// 1. UUID Scanning + Change Tracking: Fetches records by known UUIDs + discovers cloud-only records
    /// 2. Zone Change Operations: Uses CKFetchRecordZoneChangesOperation to find all records
    /// 3. Brute Force Discovery: Attempts various discovery methods
    /// 
    /// The UUID + change tracking approach should find both local records and cloud-only records.
    func fetchAllSummariesUsingRecordOperation(appCoordinator: AppDataCoordinator? = nil) async throws -> [EnhancedSummaryData] {
        guard let database = database else { return [] }

        AppLog.shared.iCloudSync("Fetching all summaries using record discovery (schema-safe)", level: .debug)

        var allSummaries: [EnhancedSummaryData] = []

        // Approach 1: UUID scanning + change tracking (most comprehensive)
        if let appCoordinator = appCoordinator {
            do {
                let summaries = try await fetchSummariesByUUIDScanning(appCoordinator: appCoordinator)
                allSummaries.append(contentsOf: summaries)
            } catch {
                AppLog.shared.iCloudSync("UUID scanning + change tracking failed: \(error.localizedDescription)", level: .error)
            }
        }

        // Approach 2: Brute force record scanning (works when change tracking fails)
        if allSummaries.isEmpty {
            do {
                let scannedSummaries = try await bruteForceRecordDiscovery()
                allSummaries.append(contentsOf: scannedSummaries)
            } catch {
                AppLog.shared.iCloudSync("Brute force scanning failed: \(error.localizedDescription)", level: .error)
            }
        }

        // Approach 2b: Direct zone changes (works without appCoordinator)
        if allSummaries.isEmpty {
            do {
                let zoneSummaries = try await fetchRecordsUsingZoneChanges()
                allSummaries.append(contentsOf: zoneSummaries)
            } catch {
                AppLog.shared.iCloudSync("Direct zone changes failed: \(error.localizedDescription)", level: .error)
            }
        }

        // Approach 3: Database changes + zone scanning (fallback)
        if allSummaries.isEmpty {
            do {
                let changesOperation = CKFetchDatabaseChangesOperation(previousServerChangeToken: nil)
                changesOperation.database = database

                var recordZoneIDs: [CKRecordZone.ID] = []
                changesOperation.recordZoneWithIDChangedBlock = { zoneID in
                    recordZoneIDs.append(zoneID)
                }

                _ = try await withCheckedThrowingContinuation { continuation in
                    changesOperation.fetchDatabaseChangesResultBlock = { result in
                        continuation.resume(with: result)
                    }
                    database.add(changesOperation)
                }

                // If no zones found, add the default zone
                if recordZoneIDs.isEmpty {
                    recordZoneIDs.append(CKRecordZone.default().zoneID)
                }

                // Use zone changes operation instead of queries
                for zoneID in recordZoneIDs {
                    do {
                        let zoneRecords = try await fetchRecordsFromZoneUsingChanges(zoneID)
                        allSummaries.append(contentsOf: zoneRecords)
                    } catch {
                        AppLog.shared.iCloudSync("Failed to fetch from zone using changes: \(error.localizedDescription)", level: .error)
                    }
                }

            } catch {
                AppLog.shared.iCloudSync("Database changes + zone scanning failed: \(error.localizedDescription)", level: .error)
            }
        }

        // Remove duplicates based on ID
        let uniqueSummaries = Dictionary(grouping: allSummaries, by: { $0.id })
            .compactMapValues { $0.first }
            .values
            .map { $0 }

        let deletionTargets = try await fetchDeletionTargets()
        let filteredSummaries = filterDeletedSummaryData(Array(uniqueSummaries), deletionTargets: deletionTargets)
        let duplicateCount = allSummaries.count - uniqueSummaries.count
        let duplicateSuffix = duplicateCount > 0 ? "; removed \(duplicateCount) duplicates" : ""
        AppLog.shared.iCloudSync(
            "Cloud summary discovery complete: \(filteredSummaries.count) summaries found\(duplicateSuffix)",
            level: .debug
        )

        return filteredSummaries
    }

    /// Fetches summaries by scanning for common UUID patterns in record names
    /// This bypasses the need for queryable fields
    private func fetchSummariesByUUIDScanning(appCoordinator: AppDataCoordinator) async throws -> [EnhancedSummaryData] {
        guard let database = database else { return [] }

        // Get all summaries from Core Data to get their IDs
        let localSummaries = try appCoordinator.coreDataManager.getAllSummaries()

        var foundSummaries: [EnhancedSummaryData] = []
        var checkedUUIDs: Set<String> = Set()

        // Phase 1: Try to fetch each local summary's CloudKit record
        for localSummary in localSummaries {
            guard let summaryId = localSummary.id else {
                AppLog.shared.iCloudSync("Local summary has no ID, skipping", level: .error)
                continue
            }

            let uuidString = summaryId.uuidString
            checkedUUIDs.insert(uuidString)

            do {
                let recordID = CKRecord.ID(recordName: uuidString)
                let record = try await database.record(for: recordID)

                // Verify this is actually a summary record before processing
                guard record.recordType == CloudKitSummaryRecord.recordType else {
                    continue
                }

                // Convert to EnhancedSummaryData
                let summary = try createEnhancedSummaryData(from: record)
                foundSummaries.append(summary)

            } catch {
                // Missing records are expected for local-only summaries. Other
                // lookup failures are actionable and should remain visible.
                if (error as? CKError)?.code != .unknownItem {
                    AppLog.shared.iCloudSync(
                        "CloudKit summary lookup failed: \(error.localizedDescription)",
                        level: .error
                    )
                }
            }
        }

        // Phase 2: Try to find cloud-only summaries using change tracking
        // This will help us discover CloudKit records that don't have local counterparts
        do {
            let zoneChangesOperation = CKFetchRecordZoneChangesOperation(
                recordZoneIDs: [CKRecordZone.default().zoneID],
                configurationsByRecordZoneID: nil
            )

            // CloudKit calls this on its own queue, so the block must be
            // `@Sendable` — a closure formed in this main-actor class otherwise
            // inherits its isolation and traps on the callback — and the
            // accumulator has to be synchronized rather than a captured `var`.
            let collectedCloudOnlyRecords = Mutex<[CKRecord]>([])
            // Phase 1 is finished, so this is a fixed set by now; the block reads a
            // snapshot of it rather than the still-mutable local.
            let alreadyCheckedUUIDs = checkedUUIDs

            zoneChangesOperation.recordWasChangedBlock = { @Sendable _, result in
                switch result {
                case .success(let record):
                    // Only process our summary records that we haven't already checked
                    if record.recordType == CloudKitSummaryRecord.recordType &&
                       !alreadyCheckedUUIDs.contains(record.recordID.recordName) {
                        collectedCloudOnlyRecords.withLock { $0.append(record) }
                    }
                case .failure(let error):
                    AppLog.shared.iCloudSync("Failed to fetch cloud-only record: \(error.localizedDescription)", level: .error)
                }
            }

            _ = try await withCheckedThrowingContinuation { continuation in
                zoneChangesOperation.fetchRecordZoneChangesResultBlock = { @Sendable result in
                    continuation.resume(with: result)
                }
                database.add(zoneChangesOperation)
            }

            // Convert the cloud-only records
            for record in collectedCloudOnlyRecords.withLock({ $0 }) {
                do {
                    let summary = try createEnhancedSummaryData(from: record)
                    foundSummaries.append(summary)
                } catch {
                    AppLog.shared.iCloudSync("Failed to convert cloud-only record: \(error.localizedDescription)", level: .error)
                }
            }

        } catch {
            AppLog.shared.iCloudSync("Change tracking failed: \(error.localizedDescription)", level: .error)
        }

        return foundSummaries
    }

    // Note: UUID pattern generation was removed to prevent integer overflow crashes
    // The current approach focuses on finding CloudKit records that correspond to local summaries

    /// Brute force record discovery - tries various approaches to find CloudKit records
    /// This method attempts to discover records when normal change tracking fails
    private func bruteForceRecordDiscovery() async throws -> [EnhancedSummaryData] {
        guard database != nil else { return [] }

        var foundSummaries: [EnhancedSummaryData] = []

        // Removed approach with hardcoded record IDs - not scalable or maintainable

        // Approach 2: Try with CKFetchRecordZoneChangesOperation but with specific configuration
        do {
            let summaries = try await fetchRecordsWithSpecificConfiguration()
            foundSummaries.append(contentsOf: summaries)
        } catch {
            AppLog.shared.iCloudSync("Configured zone changes failed: \(error.localizedDescription)", level: .error)
        }

        return foundSummaries
    }

    /// Fetches records using known IDs that were observed in sync operations

    /// Fetches records with specific zone configuration
    private func fetchRecordsWithSpecificConfiguration() async throws -> [EnhancedSummaryData] {
        guard let database = database else { return [] }

        // Try with a specific configuration that might work better
        let configuration = CKFetchRecordZoneChangesOperation.ZoneConfiguration()
        configuration.previousServerChangeToken = nil  // Get all records
        configuration.resultsLimit = 1000  // Set a reasonable limit
        configuration.desiredKeys = nil  // Get all keys

        let configsByZoneID = [CKRecordZone.default().zoneID: configuration]

        let zoneChangesOperation = CKFetchRecordZoneChangesOperation(
            recordZoneIDs: [CKRecordZone.default().zoneID],
            configurationsByRecordZoneID: configsByZoneID
        )

        // `@Sendable` and a synchronized accumulator: CloudKit calls this back on
        // its own queue, where a main-actor-isolated closure traps.
        let collectedRecords = Mutex<[CKRecord]>([])

        zoneChangesOperation.recordWasChangedBlock = { @Sendable _, result in
            switch result {
            case .success(let record):
                if record.recordType == CloudKitSummaryRecord.recordType {
                    collectedRecords.withLock { $0.append(record) }
                }
            case .failure(let error):
                AppLog.shared.iCloudSync("Failed to fetch record with configuration: \(error.localizedDescription)", level: .error)
            }
        }

        _ = try await withCheckedThrowingContinuation { continuation in
            zoneChangesOperation.fetchRecordZoneChangesResultBlock = { @Sendable result in
                continuation.resume(with: result)
            }
            database.add(zoneChangesOperation)
        }

        // Convert records to summaries
        var summaries: [EnhancedSummaryData] = []
        for record in collectedRecords.withLock({ $0 }) {
            do {
                let summary = try createEnhancedSummaryData(from: record)
                summaries.append(summary)
            } catch {
                AppLog.shared.iCloudSync("Failed to convert configured record: \(error.localizedDescription)", level: .error)
            }
        }

        return summaries
    }

    /// Fetches records using direct zone changes operation (works without appCoordinator)
    private func fetchRecordsUsingZoneChanges() async throws -> [EnhancedSummaryData] {
        guard let database = database else { return [] }

        let zoneChangesOperation = CKFetchRecordZoneChangesOperation(
            recordZoneIDs: [CKRecordZone.default().zoneID],
            configurationsByRecordZoneID: nil
        )

        // `@Sendable` and a synchronized accumulator: CloudKit calls this back on
        // its own queue, where a main-actor-isolated closure traps.
        let collectedRecords = Mutex<[CKRecord]>([])

        zoneChangesOperation.recordWasChangedBlock = { @Sendable _, result in
            switch result {
            case .success(let record):
                if record.recordType == CloudKitSummaryRecord.recordType {
                    collectedRecords.withLock { $0.append(record) }
                }
            case .failure(let error):
                AppLog.shared.iCloudSync("Failed to fetch record: \(error.localizedDescription)", level: .error)
            }
        }

        _ = try await withCheckedThrowingContinuation { continuation in
            zoneChangesOperation.fetchRecordZoneChangesResultBlock = { @Sendable result in
                continuation.resume(with: result)
            }
            database.add(zoneChangesOperation)
        }

        // Convert records to summaries
        var summaries: [EnhancedSummaryData] = []
        for record in collectedRecords.withLock({ $0 }) {
            do {
                let summary = try createEnhancedSummaryData(from: record)
                summaries.append(summary)
            } catch {
                AppLog.shared.iCloudSync("Failed to convert record: \(error.localizedDescription)", level: .error)
            }
        }

        return summaries
    }

    /// Fetches records from a specific zone using zone changes operation
    private func fetchRecordsFromZoneUsingChanges(_ zoneID: CKRecordZone.ID) async throws -> [EnhancedSummaryData] {
        guard let database = database else { return [] }

        let zoneChangesOperation = CKFetchRecordZoneChangesOperation(
            recordZoneIDs: [zoneID],
            configurationsByRecordZoneID: nil
        )

        // `@Sendable` and a synchronized accumulator: CloudKit calls this back on
        // its own queue, where a main-actor-isolated closure traps.
        let collectedRecords = Mutex<[CKRecord]>([])

        zoneChangesOperation.recordWasChangedBlock = { @Sendable _, result in
            switch result {
            case .success(let record):
                if record.recordType == CloudKitSummaryRecord.recordType {
                    collectedRecords.withLock { $0.append(record) }
                }
            case .failure(let error):
                AppLog.shared.iCloudSync("Failed to fetch record in zone: \(error.localizedDescription)", level: .error)
            }
        }

        _ = try await withCheckedThrowingContinuation { continuation in
            zoneChangesOperation.fetchRecordZoneChangesResultBlock = { @Sendable result in
                continuation.resume(with: result)
            }
            database.add(zoneChangesOperation)
        }

        // Convert records to summaries
        var summaries: [EnhancedSummaryData] = []
        for record in collectedRecords.withLock({ $0 }) {
            do {
                let summary = try createEnhancedSummaryData(from: record)
                summaries.append(summary)
            } catch {
                AppLog.shared.iCloudSync("Failed to convert record: \(error.localizedDescription)", level: .error)
            }
        }

        return summaries
    }

    /// Fetches records from a zone by scanning for existing records
    /// This bypasses the need for queryable fields
    private func fetchRecordsFromZoneByScanning(_ zoneID: CKRecordZone.ID) async throws -> [EnhancedSummaryData] {
        guard let database = database else { return [] }

        var foundRecords: [CKRecord] = []

        // Try to fetch records by attempting to access them with known patterns
        // This is a brute-force approach but should work when CloudKit queries fail

        // First, try to fetch any records that might exist in this zone
        // We'll use a very simple predicate that should work
        do {
            let query = CKQuery(recordType: CloudKitSummaryRecord.recordType, predicate: NSPredicate(value: true))

            // Try with a very small limit first
            let (matchResults, _) = try await database.records(matching: query, inZoneWith: zoneID, desiredKeys: nil, resultsLimit: 1)

            for (_, result) in matchResults {
                switch result {
                case .success(let record):
                    foundRecords.append(record)
                case .failure(let error):
                    AppLog.shared.iCloudSync("Record fetch error: \(error.localizedDescription)", level: .error)
                }
            }

        } catch {
            AppLog.shared.iCloudSync("Zone query failed: \(error.localizedDescription)", level: .error)
        }

        // If we found some records, try to fetch more with a larger limit
        if !foundRecords.isEmpty {
            do {
                let query = CKQuery(recordType: CloudKitSummaryRecord.recordType, predicate: NSPredicate(value: true))
                let (matchResults, _) = try await database.records(matching: query, inZoneWith: zoneID, desiredKeys: nil, resultsLimit: 1000)

                foundRecords.removeAll()
                for (_, result) in matchResults {
                    switch result {
                    case .success(let record):
                        foundRecords.append(record)
                    case .failure(let error):
                        AppLog.shared.iCloudSync("Record fetch error: \(error.localizedDescription)", level: .error)
                    }
                }

            } catch {
                AppLog.shared.iCloudSync("Extended zone query failed: \(error.localizedDescription)", level: .error)
            }
        }

        // Convert records to summaries
        var summaries: [EnhancedSummaryData] = []
        for record in foundRecords {
            do {
                let summary = try createEnhancedSummaryData(from: record)
                summaries.append(summary)
            } catch {
                AppLog.shared.iCloudSync("Failed to decode record: \(error.localizedDescription)", level: .error)
            }
        }

        return summaries
    }

    /// Creates a Core Data summary entry from cloud summary data.
    /// Returns `true` when a Core Data row was actually persisted.
    @discardableResult
    private func createCoreDataSummary(from cloudSummary: EnhancedSummaryData, appCoordinator: AppDataCoordinator) async throws -> Bool {
        let localRecordingId: UUID?
        if let cloudRecordingId = cloudSummary.recordingId {
            // A cloud recording UUID is authoritative. Do not map it to another local
            // recording by filename when the UUID is present.
            localRecordingId = try appCoordinator.coreDataManager.fetchRecording(id: cloudRecordingId)?.id
        } else {
            localRecordingId = try appCoordinator.coreDataManager.fetchRecording(url: cloudSummary.recordingURL)?.id
        }

        if let localRecordingId,
           try appCoordinator.coreDataManager.fetchRecording(id: localRecordingId)?.isCloudSyncDisabled == true {
            AppLog.shared.iCloudSync("Skipping cloud summary for a recording marked Keep on This Device", level: .debug)
            return false
        }

        if let recordingId = localRecordingId {
            // Upsert by the cloud summary UUID so restore is idempotent and does not create a
            // second summary for a recording that already has one.
            try appCoordinator.upsertSummary(
                cloudSummary,
                for: recordingId,
                transcriptId: cloudSummary.transcriptId,
                identityPolicy: .incomingSummary
            )
            AppLog.shared.iCloudSync("Upserted linked Core Data entry for cloud summary")
            return true
        } else {
            // Create orphaned summary entry (similar to "summary-only recordings")
            AppLog.shared.iCloudSync("Creating orphaned Core Data summary entry (no local recording/transcript)", level: .debug)
            try await createOrphanedSummaryEntry(cloudSummary, appCoordinator: appCoordinator)
            return true
        }
    }

    /// Creates an orphaned summary entry in Core Data (without recording/transcript links)
    private func createOrphanedSummaryEntry(_ cloudSummary: EnhancedSummaryData, appCoordinator: AppDataCoordinator) async throws {
        _ = try appCoordinator.coreDataManager.upsertOrphanedSummary(cloudSummary)

        AppLog.shared.iCloudSync("Created orphaned Core Data summary entry")
    }

    // MARK: - Conflict Resolution Methods

    func resolveConflict(_ conflict: SyncConflict, useLocal: Bool) async throws {
        let resolvedSummary = useLocal ? conflict.localSummary : conflict.cloudSummary

        // Remove from pending conflicts
        await MainActor.run {
            self.pendingConflicts.removeAll { $0.summaryId == conflict.summaryId }
        }

        // Sync the resolved version
        try await syncSummary(resolvedSummary)
    }

    private func handleSyncConflict(localSummary: EnhancedSummaryData, cloudRecord: CKRecord) async throws -> EnhancedSummaryData? {
        let cloudSummary = try createEnhancedSummaryData(from: cloudRecord)

        // Check if there's actually a conflict
        if localSummary.summary == cloudSummary.summary &&
           localSummary.tasks == cloudSummary.tasks &&
           localSummary.reminders == cloudSummary.reminders {
            // No real conflict, just timestamp differences
            return localSummary
        }

        // Determine conflict type
        let conflictType: SyncConflict.ConflictType
        if localSummary.summary != cloudSummary.summary {
            conflictType = .contentMismatch
        } else if localSummary.generatedAt != cloudSummary.generatedAt {
            conflictType = .timestampMismatch
        } else {
            conflictType = .deviceMismatch
        }

        let conflict = SyncConflict(
            summaryId: localSummary.id,
            localSummary: localSummary,
            cloudSummary: cloudSummary,
            conflictType: conflictType
        )

        // Apply conflict resolution strategy
        switch conflictResolutionStrategy {
        case .newerWins:
            return localSummary.generatedAt > cloudSummary.generatedAt ? localSummary : cloudSummary

        case .deviceWins:
            return localSummary

        case .cloudWins:
            return cloudSummary

        case .manual:
            // Add to pending conflicts for user resolution
            await MainActor.run {
                self.pendingConflicts.append(conflict)
            }
            return nil
        }
    }

    // MARK: - Network Monitoring

    private func setupNetworkMonitoring() {
        // Skip network monitoring in preview environments
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" ||
                       ProcessInfo.processInfo.processName.contains("PreviewShell") ||
                       ProcessInfo.processInfo.arguments.contains("--enable-previews")

        if isPreview {
            networkStatus = .available
            return
        }

        networkMonitor = NetworkMonitor { [weak self] status in
            Task { @MainActor in
                self?.networkStatus = status

                // Resume sync when network becomes available. Anything CloudKit
                // deferred is eligible again as soon as its window has passed.
                if status.canSync, let self, self.isEnabled {
                    if self.hasPendingCloudWork {
                        NotificationCenter.default.post(
                            name: iCloudStorageManager.networkRestoredNotification,
                            object: nil
                        )
                    }
                    await self.performPeriodicSync()
                }
            }
        }
    }

    // MARK: - Private Methods

    private func updateSyncStatus(_ status: SyncStatus) async {
        await MainActor.run {
            self.syncStatus = status

            if case .failed(let error) = status {
                self.lastError = error
            } else {
                self.lastError = nil
            }
        }
    }

    // MARK: - Auto-Backup Methods

    /// Call this after significant data changes (new recording, transcript, or summary)
    /// to schedule an automatic backup to iCloud. The backup is debounced so rapid
    /// changes are batched together.
    func scheduleAutoBackup(appCoordinator: AppDataCoordinator) {
        guard isEnabled else { return }
        guard !isManualCloudTransferInProgress else { return }

        // Something local changed, so there is work whatever any throttle says.
        hasPendingLocalChanges = true

        // Debounce only: reset the timer on each call so a burst of edits becomes
        // one upload. The maintenance throttle deliberately does not extend this —
        // making a user's edit wait out a 15-minute window is what made a one-line
        // rename look like it had failed to sync.
        autoBackupTimer?.invalidate()
        autoBackupTimer = Timer.scheduledTimer(
            withTimeInterval: autoBackupDebounceInterval,
            repeats: false
        ) { [weak self] _ in
            guard let self = self else { return }
            Task { @MainActor in
                await self.performAutoBackup(appCoordinator: appCoordinator)
            }
        }
    }

    private func performAutoBackup(appCoordinator: AppDataCoordinator) async {
        guard isEnabled else { return }
        guard !isManualCloudTransferInProgress else { return }

        // Read user preferences with the same defaults as SettingsView's @AppStorage declarations.
        // UserDefaults.bool returns false for unset keys, so we must check for explicit values.
        let defaults = UserDefaults.standard
        let includeAudio = defaults.object(forKey: "iCloudBackupIncludeAudioFiles") != nil
            ? defaults.bool(forKey: "iCloudBackupIncludeAudioFiles")
            : false  // default: off (audio can be large)
        let includeSettings = defaults.object(forKey: "iCloudBackupIncludeSettings") != nil
            ? defaults.bool(forKey: "iCloudBackupIncludeSettings")
            : true   // default: on
        let includeSensitive = defaults.object(forKey: "iCloudBackupIncludeSensitiveSettings") != nil
            ? defaults.bool(forKey: "iCloudBackupIncludeSensitiveSettings")
            : false  // default: off for sensitive values

        let options = CloudBackupOptions(
            includeAudioFiles: includeAudio,
            includeSettings: includeSettings,
            includeSensitiveSettings: includeSettings && includeSensitive
        )

        do {
            let result = try await backupAllDataToiCloud(appCoordinator: appCoordinator, options: options)
            // Only a completed run clears the pending flag or advances the throttle;
            // a failure has to leave the work looking outstanding.
            hasPendingLocalChanges = false
            lastAutoBackupDate = Date()
            if !result.wasSkippedNoChanges {
                AppLog.shared.iCloudSync("Auto-backup complete: \(result.recordingsBackedUp) recordings, \(result.transcriptsBackedUp) transcripts, \(result.summariesBackedUp) summaries")
            }
        } catch {
            AppLog.shared.iCloudSync("Auto-backup failed (will retry on next data change): \(error.localizedDescription)", level: .error)
        }
    }

    // MARK: - Routine trigger gate

    /// Set by any local create or edit, cleared only by a completed upload.
    private(set) var hasPendingLocalChanges = false

    private static let lastSuccessfulRoutineSyncKey = "iCloudLastSuccessfulRoutineSyncV1"
    /// How long a quiet device may go before an activation is worth a check.
    private static let routineSyncStaleInterval: TimeInterval = 900

    var lastSuccessfulRoutineSyncDate: Date? {
        get { UserDefaults.standard.object(forKey: Self.lastSuccessfulRoutineSyncKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: Self.lastSuccessfulRoutineSyncKey) }
    }

    /// Durable work waiting to go out. Deletions count even when nothing else does.
    var hasPendingCloudWork: Bool {
        hasPendingLocalChanges ||
            pendingCloudDeletionCount > 0
    }

    /// Whether an automatic trigger has earned a run.
    ///
    /// A cold launch forces one; the activation notification that follows it a
    /// moment later finds that run in flight and joins it, so the pair produces one
    /// sync rather than two.
    func shouldStartRoutineSnapshot(force: Bool, appCoordinator: AppDataCoordinator? = nil) async throws -> Bool {
        guard isEnabled else { return false }
        if force { return true }
        // Never start work CloudKit has asked us to hold off on.
        if cloudExecutor.isDeferred { return false }
        if hasPendingCloudWork { return true }
        // `hasPendingLocalChanges` only catches the paths that remember to set it.
        // A rename made straight through `CoreDataManager` sets nothing, and the
        // edit then waited out the maintenance window. The backup signature covers
        // every local edit however it was made, so it — not the flag — is the
        // authority on whether there is anything to send.
        if let appCoordinator, try await localDataDiffersFromLastBackup(appCoordinator: appCoordinator) {
            return true
        }
        guard let lastSuccess = lastSuccessfulRoutineSyncDate else { return true }
        return Date().timeIntervalSince(lastSuccess) >= Self.routineSyncStaleInterval
    }

    /// Whether the local dataset still matches what the last completed backup sent.
    /// A local Core Data read; far cheaper than the CloudKit round trip it decides.
    ///
    /// It runs on every activation, sync or not, and reads and hashes the whole
    /// library — so it runs on a background context, not the main actor. Only
    /// saved rows are seen; every library mutation saves through
    /// `CoreDataManager`, and queued cloud work is caught by `hasPendingCloudWork`.
    private func localDataDiffersFromLastBackup(appCoordinator: AppDataCoordinator) async throws -> Bool {
        guard let storedSignature = UserDefaults.standard.string(forKey: Self.backupStateSignatureKey) else {
            return true
        }

        let options = currentCloudBackupOptions()
        let settings = options.includeSettings
            ? collectSettingsForBackup(includeSensitiveSettings: options.includeSensitiveSettings)
            : nil
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let currentSignature = try await appCoordinator.coreDataManager.performBackgroundRead(
            operation: "backupSignature"
        ) { context in
            let selection = Self.backupSourceSelection(
                allRecordings: try context.fetch(RecordingEntry.fetchRequest()),
                allTranscripts: try context.fetch(TranscriptEntry.fetchRequest()),
                allSummaries: try context.fetch(SummaryEntry.fetchRequest())
            )
            let input = Self.backupSignatureInput(
                recordings: selection.recordings,
                transcripts: selection.transcripts,
                summaries: selection.summaries,
                options: options,
                settings: settings,
                documentsURL: documentsURL
            )
            return Self.backupStateSignature(for: input)
        }
        return currentSignature != storedSignature
    }

    private func setupPeriodicSync() {
        syncTimer?.invalidate()

        // Calculate adaptive sync interval based on battery and network conditions
        let syncInterval = calculateAdaptiveSyncInterval()

        syncTimer = Timer.scheduledTimer(withTimeInterval: syncInterval, repeats: true) { _ in
            Task {
                await self.performPeriodicSync()
            }
        }

    }

    private func calculateAdaptiveSyncInterval() -> TimeInterval {
        // Base interval
        var interval: TimeInterval = 300 // 5 minutes default

        // Adjust based on battery state
        if performanceOptimizer.batteryInfo.shouldOptimizeForBattery {
            interval = 600 // 10 minutes for battery optimization
        }

        // Adjust based on network status
        switch networkStatus {
        case .limited:
            interval *= 2 // Double interval for limited network
        case .unavailable:
            interval *= 4 // Quadruple interval for unavailable network
        case .available:
            break // Use calculated interval
        }

        // Adjust based on memory usage
        if performanceOptimizer.memoryUsage.isHighUsage {
            interval *= 1.5 // Increase interval when memory usage is high
        }

        return interval
    }

    private func performPeriodicSync() async {
        guard isEnabled else { return }
        guard !isManualCloudTransferInProgress else { return }

        // Check if we should skip sync based on current conditions
        if shouldSkipSync() {
            return
        }

        // Check auto-sync mode
        switch autoSyncMode {
        case .disabled:
            return
        case .changesOnly:
            // Use verbose logging instead of regular print to reduce console noise
            if PerformanceOptimizer.shouldLogEngineInitialization() {
                AppLog.shared.iCloudSync("Skipping full periodic sync - only syncing changes as they occur", level: .debug)
            }
            // Only sync summaries that have been queued for sync
            if !pendingSyncQueue.isEmpty {
                AppLog.shared.iCloudSync("Syncing queued changes (\(pendingSyncQueue.count) items)", level: .debug)
                await performBatchSync()
            }
            return
        case .periodic:
            AppLog.shared.iCloudSync("Performing full periodic sync (legacy mode)")
            // Fall through to existing behavior
        }

        do {
            // Perform battery-aware sync (only in periodic mode)
            try await performBatteryAwareSync()
        } catch {
            AppLog.shared.iCloudSync("Periodic sync failed: \(error.localizedDescription)", level: .error)
            await updateSyncStatus(.failed(error.localizedDescription))
        }
    }

    private func shouldSkipSync() -> Bool {
        if isManualCloudTransferInProgress {
            return true
        }

        // Skip sync if battery is critically low
        if performanceOptimizer.batteryInfo.isLowBattery {
            return true
        }

        // Skip sync if network is unavailable
        if !networkStatus.canSync {
            return true
        }

        // Skip sync if memory usage is critical
        if performanceOptimizer.memoryUsage.usageLevel == .critical {
            return true
        }

        return false
    }

    private func isCloudSyncDisabled(for summary: EnhancedSummaryData) -> Bool {
        guard let recordingId = summary.recordingId else {
            return false
        }
        let context = PersistenceController.shared.container.viewContext
        let fetchRequest: NSFetchRequest<RecordingEntry> = RecordingEntry.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "id == %@", recordingId as CVarArg)
        fetchRequest.fetchLimit = 1
        return ((try? context.fetch(fetchRequest).first)?.isCloudSyncDisabled) == true
    }

    private func performBatteryAwareSync() async throws {
        // Apply battery-aware network settings
        if performanceOptimizer.batteryInfo.shouldOptimizeForBattery {
            AppLog.shared.iCloudSync("Using battery-optimized sync settings", level: .debug)

            // Use smaller batch sizes for battery optimization
            let batchSize = 5 // Reduced from default
            try await syncSummariesInBatches(batchSize: batchSize)
        } else {
            // Use standard sync
            try await syncAllSummaries()
        }
    }

    /// Uploads with a smaller batch size than usual. Used when the device asks for
    /// battery-friendly behaviour: fewer records per request, same number of passes.
    private func syncSummariesInBatches(batchSize: Int) async throws {
        AppLog.shared.iCloudSync("Syncing summaries in batches of \(batchSize)", level: .debug)

        let previousLimits = cloudExecutor.limits
        cloudExecutor.limits.metadataBatchSize = max(1, batchSize)
        defer { cloudExecutor.limits = previousLimits }

        try await syncAllSummaries()
    }

    private func setupCloudKitSchema() async {

        guard let database = database else { return }

        // Create a temporary record to ensure the record type exists.
        let tempID = CKRecord.ID(recordName: UUID().uuidString)
        let tempRecord = CKRecord(recordType: CloudKitSummaryRecord.recordType, recordID: tempID)

        // Populate all known fields so the schema matches production usage
        tempRecord[CloudKitSummaryRecord.recordingIdField] = UUID().uuidString
        tempRecord[CloudKitSummaryRecord.transcriptIdField] = UUID().uuidString
        tempRecord[CloudKitSummaryRecord.recordingURLField] = ""
        tempRecord[CloudKitSummaryRecord.recordingNameField] = CloudKitSummaryRecord.schemaBootstrapRecordingName
        tempRecord[CloudKitSummaryRecord.recordingDateField] = Date()
        tempRecord[CloudKitSummaryRecord.summaryField] = ""
        tempRecord[CloudKitSummaryRecord.tasksField] = Data()
        tempRecord[CloudKitSummaryRecord.remindersField] = Data()
        tempRecord[CloudKitSummaryRecord.titlesField] = Data()
        tempRecord[CloudKitSummaryRecord.contentTypeField] = ContentType.general.rawValue
        tempRecord[CloudKitSummaryRecord.aiMethodField] = CloudKitSummaryRecord.schemaBootstrapAIMethod
        tempRecord[CloudKitSummaryRecord.generatedAtField] = Date()
        tempRecord[CloudKitSummaryRecord.versionField] = 1
        tempRecord[CloudKitSummaryRecord.wordCountField] = 0
        tempRecord[CloudKitSummaryRecord.originalLengthField] = 0
        tempRecord[CloudKitSummaryRecord.compressionRatioField] = 0.0
        tempRecord[CloudKitSummaryRecord.confidenceField] = 0.0
        tempRecord[CloudKitSummaryRecord.processingTimeField] = 0.0
        tempRecord[CloudKitSummaryRecord.deviceIdentifierField] = deviceIdentifier
        tempRecord[CloudKitSummaryRecord.lastModifiedField] = Date()

        do {
            _ = try await database.save(tempRecord)
            try await database.deleteRecord(withID: tempID)
        } catch {
            AppLog.shared.iCloudSync("Failed to set up CloudKit schema: \(error.localizedDescription)", level: .error)
        }
    }

    private func createCloudKitRecord(from summary: EnhancedSummaryData) throws -> CKRecord {
        let recordID = CKRecord.ID(recordName: summary.id.uuidString)
        let record = CKRecord(recordType: CloudKitSummaryRecord.recordType, recordID: recordID)

        // ID fields for linking
        record[CloudKitSummaryRecord.recordingIdField] = summary.recordingId?.uuidString
        record[CloudKitSummaryRecord.transcriptIdField] = summary.transcriptId?.uuidString

        // Basic fields
        record[CloudKitSummaryRecord.recordingURLField] = summary.recordingURL.absoluteString
        record[CloudKitSummaryRecord.recordingNameField] = summary.recordingName
        record[CloudKitSummaryRecord.recordingDateField] = summary.recordingDate
        record[CloudKitSummaryRecord.summaryField] = summary.summary
        record[CloudKitSummaryRecord.contentTypeField] = summary.contentType.rawValue
        record[CloudKitSummaryRecord.aiMethodField] = SummaryMetadataCodec.encode(
            aiEngine: summary.aiEngine,
            aiModel: summary.aiModel,
            promptTemplate: summary.promptTemplate
        )
        record[CloudKitSummaryRecord.generatedAtField] = summary.generatedAt
        record[CloudKitSummaryRecord.versionField] = summary.version
        record[CloudKitSummaryRecord.wordCountField] = summary.wordCount
        record[CloudKitSummaryRecord.originalLengthField] = summary.originalLength
        record[CloudKitSummaryRecord.compressionRatioField] = summary.compressionRatio
        record[CloudKitSummaryRecord.confidenceField] = summary.confidence
        record[CloudKitSummaryRecord.processingTimeField] = summary.processingTime
        record[CloudKitSummaryRecord.deviceIdentifierField] = deviceIdentifier
        record[CloudKitSummaryRecord.lastModifiedField] = Date()

        // Encode complex objects as Data
        do {
            let tasksData = try JSONEncoder().encode(summary.tasks)
            record[CloudKitSummaryRecord.tasksField] = tasksData

            let remindersData = try JSONEncoder().encode(summary.reminders)
            record[CloudKitSummaryRecord.remindersField] = remindersData

            let titlesData = try JSONEncoder().encode(summary.titles)
            record[CloudKitSummaryRecord.titlesField] = titlesData
        } catch {
            AppLog.shared.iCloudSync("Failed to encode complex objects: \(error.localizedDescription)", level: .error)
            throw error
        }

        return record
    }

    private func updateCloudKitRecord(_ record: CKRecord, from summary: EnhancedSummaryData) {
        // Update basic fields
        record[CloudKitSummaryRecord.recordingURLField] = summary.recordingURL.absoluteString
        record[CloudKitSummaryRecord.recordingNameField] = summary.recordingName
        record[CloudKitSummaryRecord.recordingDateField] = summary.recordingDate
        record[CloudKitSummaryRecord.summaryField] = summary.summary
        record[CloudKitSummaryRecord.contentTypeField] = summary.contentType.rawValue
        record[CloudKitSummaryRecord.aiMethodField] = SummaryMetadataCodec.encode(
            aiEngine: summary.aiEngine,
            aiModel: summary.aiModel,
            promptTemplate: summary.promptTemplate
        )
        record[CloudKitSummaryRecord.generatedAtField] = summary.generatedAt
        record[CloudKitSummaryRecord.versionField] = summary.version
        record[CloudKitSummaryRecord.wordCountField] = summary.wordCount
        record[CloudKitSummaryRecord.originalLengthField] = summary.originalLength
        record[CloudKitSummaryRecord.compressionRatioField] = summary.compressionRatio
        record[CloudKitSummaryRecord.confidenceField] = summary.confidence
        record[CloudKitSummaryRecord.processingTimeField] = summary.processingTime
        record[CloudKitSummaryRecord.deviceIdentifierField] = deviceIdentifier
        record[CloudKitSummaryRecord.lastModifiedField] = Date()

        // Encode complex objects as Data
        do {
            let tasksData = try JSONEncoder().encode(summary.tasks)
            record[CloudKitSummaryRecord.tasksField] = tasksData

            let remindersData = try JSONEncoder().encode(summary.reminders)
            record[CloudKitSummaryRecord.remindersField] = remindersData

            let titlesData = try JSONEncoder().encode(summary.titles)
            record[CloudKitSummaryRecord.titlesField] = titlesData
        } catch {
            AppLog.shared.iCloudSync("Failed to encode complex objects during update: \(error.localizedDescription)", level: .error)
        }
    }

    private func createEnhancedSummaryData(from record: CKRecord) throws -> EnhancedSummaryData {
        // Extract basic fields
        guard let recordingURLString = record[CloudKitSummaryRecord.recordingURLField] as? String,
              let recordingURL = URL(string: recordingURLString),
              let recordingName = record[CloudKitSummaryRecord.recordingNameField] as? String,
              let recordingDate = record[CloudKitSummaryRecord.recordingDateField] as? Date,
              let summary = record[CloudKitSummaryRecord.summaryField] as? String,
              let contentTypeString = record[CloudKitSummaryRecord.contentTypeField] as? String,
              let contentType = ContentType(rawValue: contentTypeString),
              let aiMethod = record[CloudKitSummaryRecord.aiMethodField] as? String,
              let originalLength = record[CloudKitSummaryRecord.originalLengthField] as? Int else {
            throw NSError(domain: "iCloudStorageManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing required fields in CloudKit record"])
        }

        // Extract IDs with proper UUID conversion. The legacy record name is the
        // summary ID; the parent recording ID lives in its explicit field.
        let recordingId = (record[CloudKitSummaryRecord.recordingIdField] as? String)
            .flatMap { UUID(uuidString: $0) }
        let transcriptId: UUID? = {
            if let transcriptIdString = record[CloudKitSummaryRecord.transcriptIdField] as? String {
                return UUID(uuidString: transcriptIdString)
            }
            return nil
        }()

        // Extract additional metadata fields
        let generatedAt = record[CloudKitSummaryRecord.generatedAtField] as? Date ?? Date()
        let version = record[CloudKitSummaryRecord.versionField] as? Int ?? 1
        let wordCount = record[CloudKitSummaryRecord.wordCountField] as? Int ?? 0
        let compressionRatio = record[CloudKitSummaryRecord.compressionRatioField] as? Double ?? 0.0
        let confidence = record[CloudKitSummaryRecord.confidenceField] as? Double ?? 0.0
        let processingTime = record[CloudKitSummaryRecord.processingTimeField] as? TimeInterval ?? 0

        // Decode complex objects
        var tasks: [TaskItem] = []
        var reminders: [ReminderItem] = []
        var titles: [TitleItem] = []

        if let tasksData = record[CloudKitSummaryRecord.tasksField] as? Data {
            tasks = (try? JSONDecoder().decode([TaskItem].self, from: tasksData)) ?? []
        }

        if let remindersData = record[CloudKitSummaryRecord.remindersField] as? Data {
            reminders = (try? JSONDecoder().decode([ReminderItem].self, from: remindersData)) ?? []
        }

        if let titlesData = record[CloudKitSummaryRecord.titlesField] as? Data {
            titles = (try? JSONDecoder().decode([TitleItem].self, from: titlesData)) ?? []
        }

        // Use the summary ID from the CloudKit record ID.
        let summaryId = UUID(uuidString: record.recordID.recordName) ?? UUID()

        let decodedMetadata = SummaryMetadataCodec.decode(aiMethod)
        let engine = decodedMetadata.engine ?? SummaryMetadataCodec.inferredEngine(from: decodedMetadata.model)

        return EnhancedSummaryData(
            id: summaryId,
            recordingId: recordingId,
            transcriptId: transcriptId,
            recordingURL: recordingURL,
            recordingName: recordingName,
            recordingDate: recordingDate,
            summary: summary,
            tasks: tasks,
            reminders: reminders,
            titles: titles,
            contentType: contentType,
            aiEngine: engine,
            aiModel: decodedMetadata.model,
            promptTemplate: decodedMetadata.promptTemplate,
            originalLength: originalLength,
            processingTime: processingTime,
            generatedAt: generatedAt,
            version: version,
            wordCount: wordCount,
            compressionRatio: compressionRatio,
            confidence: confidence
        )
    }

    /// Clears all sync state (useful for testing or resetting)
    func clearSyncState() {
        syncingSummaries.removeAll()
        recentlySyncedSummaries.removeAll()
        pendingSyncQueue.removeAll()
        syncDebounceTimer?.invalidate()
        syncDebounceTimer = nil
    }

    /// Manually triggers a sync of all pending summaries (useful for testing)
    func triggerManualSync() async {
        AppLog.shared.iCloudSync("Manual sync triggered")
        await performBatchSync()
    }

    /// Tests CloudKit fetch functionality (useful for debugging)
    func testCloudKitFetch() async -> String {
        AppLog.shared.iCloudSync("Testing CloudKit fetch functionality", level: .debug)

        do {
            let summaries = try await fetchAllSummariesUsingRecordOperation(appCoordinator: nil)
            return "✅ CloudKit fetch test successful: Found \(summaries.count) summaries"
        } catch {
            return "❌ CloudKit fetch test failed: \(error.localizedDescription)"
        }
    }

    /// Tests CloudKit connectivity and shows available record types
    func testCloudKitConnectivity() async -> String {
        guard let database = database else {
            return "❌ CloudKit database not available"
        }

        var result = "🧪 CloudKit Connectivity Test:\n"
        result += "Database Scope: \(database.databaseScope == .public ? "Public" : "Private")\n"
        result += "Record Type: \(CloudKitSummaryRecord.recordType)\n\n"

        // Test 1: Try to fetch a single record with a simple query
        result += "Test 1: Simple Query\n"
        do {
            let query = CKQuery(recordType: CloudKitSummaryRecord.recordType, predicate: NSPredicate(value: true))
            let (matchResults, _) = try await database.records(matching: query, resultsLimit: 1)
            result += "✅ Simple query successful: \(matchResults.count) results\n"
        } catch {
            result += "❌ Simple query failed: \(error.localizedDescription)\n"
            if let ckError = error as? CKError {
                result += "   Error Code: \(ckError.code.rawValue)\n"
                result += "   Error Description: \(ckError.localizedDescription)\n"
            }
        }

        // Test 2: Try to fetch with different predicates
        result += "\nTest 2: Different Predicates\n"
        let predicates = [
            NSPredicate(format: "TRUEPREDICATE"),
            NSPredicate(format: "FALSEPREDICATE"),
            NSPredicate(format: "recordType == %@", CloudKitSummaryRecord.recordType)
        ]

        for (index, predicate) in predicates.enumerated() {
            do {
                let query = CKQuery(recordType: CloudKitSummaryRecord.recordType, predicate: predicate)
                let (matchResults, _) = try await database.records(matching: query, resultsLimit: 1)
                result += "✅ Predicate \(index + 1) successful: \(matchResults.count) results\n"
            } catch {
                result += "❌ Predicate \(index + 1) failed: \(error.localizedDescription)\n"
            }
        }

        // Test 3: Try to fetch from specific zone
        result += "\nTest 3: Zone-Specific Query\n"
        do {
            let query = CKQuery(recordType: CloudKitSummaryRecord.recordType, predicate: NSPredicate(value: true))
            let (matchResults, _) = try await database.records(matching: query, inZoneWith: CKRecordZone.default().zoneID, desiredKeys: nil, resultsLimit: 1)
            result += "✅ Zone query successful: \(matchResults.count) results\n"
        } catch {
            result += "❌ Zone query failed: \(error.localizedDescription)\n"
        }

        // Test 4: Try to fetch with different record types
        result += "\nTest 4: Different Record Types\n"
        let recordTypes = ["CD_EnhancedSummary", "Summary", "EnhancedSummary", "CloudKitSummaryRecord"]

        for recordType in recordTypes {
            do {
                let query = CKQuery(recordType: recordType, predicate: NSPredicate(value: true))
                let (matchResults, _) = try await database.records(matching: query, resultsLimit: 1)
                result += "✅ Record type '\(recordType)': \(matchResults.count) results\n"
            } catch {
                result += "❌ Record type '\(recordType)': \(error.localizedDescription)\n"
            }
        }

        // Test 5: Try to fetch a record by ID (this should work regardless of schema)
        result += "\nTest 5: Record Fetch by ID\n"
        do {
            // Try to fetch a test record by ID
            let testUUID = UUID()
            let recordID = CKRecord.ID(recordName: testUUID.uuidString)
            _ = try await database.record(for: recordID)
            result += "✅ Record fetch by ID successful (unexpected - record shouldn't exist)\n"
        } catch {
            if let ckError = error as? CKError {
                switch ckError.code {
                case .unknownItem:
                    result += "✅ Record fetch by ID working correctly (record doesn't exist, as expected)\n"
                default:
                    result += "❌ Record fetch by ID failed: \(ckError.localizedDescription)\n"
                }
            } else {
                result += "❌ Record fetch by ID failed: \(error.localizedDescription)\n"
            }
        }

        return result
    }

    /// Returns current sync statistics for debugging
    func getSyncStats() -> String {
        return """
        Sync Status: \(syncStatus)
        Currently Syncing: \(syncingSummaries.count)
        Recently Synced: \(recentlySyncedSummaries.count)
        Pending in Queue: \(pendingSyncQueue.count)
        Last Sync: \(lastSyncDate?.description ?? "Never")
        """
    }

    /// Diagnoses CloudKit schema and connectivity issues
    func diagnoseCloudKitIssues() async -> String {
        guard let database = database else {
            return "❌ CloudKit database not available"
        }

        var diagnosis = "🔍 CloudKit Diagnosis:\n"
        diagnosis += "Database Scope: \(database.databaseScope == .public ? "Public" : "Private")\n"
        diagnosis += "Record Type: \(CloudKitSummaryRecord.recordType)\n\n"

        // Run the comprehensive connectivity test
        diagnosis += await testCloudKitConnectivity()

        // Test zone discovery
        diagnosis += "\n🔍 Zone Discovery Test:\n"
        do {
            let changesOperation = CKFetchDatabaseChangesOperation(previousServerChangeToken: nil)
            changesOperation.database = database

            var zoneCount = 0
            changesOperation.recordZoneWithIDChangedBlock = { _ in
                zoneCount += 1
            }

            _ = try await withCheckedThrowingContinuation { continuation in
                changesOperation.fetchDatabaseChangesResultBlock = { result in
                    continuation.resume(with: result)
                }
                database.add(changesOperation)
            }

            diagnosis += "✅ Zone discovery successful: \(zoneCount) zones found\n"
        } catch {
            diagnosis += "❌ Zone discovery failed: \(error.localizedDescription)\n"
        }

        // Test UUID scanning approach
        diagnosis += "\n🔍 UUID Scanning Test:\n"
        diagnosis += "⚠️ UUID scanning requires appCoordinator parameter, skipping test\n"
        // Note: This test would require an appCoordinator instance to work properly

        return diagnosis
    }

    /// Every record type this app has ever written to its private database.
    /// Used only as a backstop sweep for the change-feed enumeration in
    /// `eraseAlliCloudData()`.
    private static let allKnownCloudRecordTypes: [CKRecord.RecordType] = [
        CloudKitSummaryRecord.recordType,
        backupRecordingRecordType,
        backupTranscriptRecordType,
        backupSummaryRecordType,
        backupSettingsRecordType,
        backupContentIndexRecordType,
        backupDeletionRecordType
    ]

    /// Erases everything this app stores in the user's private iCloud database.
    ///
    /// This is the nuclear maintenance option. It deletes every record the app
    /// owns — legacy summary sync records, backup records for recordings,
    /// transcripts and summaries (including their uploaded audio assets), the
    /// backed-up settings and content index records, and the deletion tombstones
    /// that would otherwise suppress a later re-upload. Custom record zones are
    /// dropped whole; the default zone cannot be deleted, so its records are
    /// enumerated and removed in batches.
    ///
    /// Nothing local is touched: Core Data and on-disk audio are left exactly as
    /// they are, so the user can follow this with a fresh backup that repopulates
    /// iCloud from this device.
    func eraseAlliCloudData() async throws -> CloudEraseResult {
        guard isEnabled else {
            throw NSError(
                domain: "iCloudStorageManager",
                code: 4012,
                userInfo: [NSLocalizedDescriptionKey: "Enable iCloud Sync before erasing iCloud data."]
            )
        }

        try await validateiCloudAccountAvailability()

        // The whole wipe runs as one coordinated operation. Flagging a manual
        // transfer only stops *new* automatic work from starting: a snapshot
        // already in flight would carry on and could save its records back after
        // the enumeration had passed them, leaving content behind while the erase
        // reported success.
        var result = CloudEraseResult()
        try await operationCoordinator.submit(
            intent: .erase,
            allowJoiningRunningOperation: false,
            coalescesWithEquivalentRequests: false
        ) { [weak self] in
            guard let self else { return }
            result = try await self.performErase()
        }
        return result
    }

    private func performErase() async throws -> CloudEraseResult {
        // Hold off automatic sync and auto-backup for the whole wipe, otherwise a
        // background upload can repopulate the container while it is being erased.
        isManualCloudTransferInProgress = true
        defer { isManualCloudTransferInProgress = false }

        await updateSyncStatus(.syncing)
        AppLog.shared.iCloudSync("Starting full iCloud erase of this app's private database")

        var result = CloudEraseResult()

        do {
            // Custom zones can be dropped wholesale, which removes their records too.
            let customZoneIDs = try await cloudTransport.allRecordZoneIDs()
                .filter { $0 != CKRecordZone.default().zoneID }

            if !customZoneIDs.isEmpty {
                let deletedZoneIDs = try await cloudTransport.deleteRecordZones(withIDs: customZoneIDs)
                result.zonesDeleted += deletedZoneIDs.count
                for zoneID in customZoneIDs where !deletedZoneIDs.contains(zoneID) {
                    result.failures.append("Zone \(zoneID.zoneName): could not be deleted")
                }
            }

            // The default zone itself cannot be deleted, so remove its records.
            var recordIDs = try await defaultZoneRecordIDs()
            recordIDs.append(contentsOf: try await queriedRecordIDsForKnownTypes())

            let deletion = try await deleteCloudRecordsInBatches(recordIDs)
            result.recordsDeleted = deletion.deleted
            result.failures.append(contentsOf: deletion.failures)

            // Forget the local markers describing what is (or was) in iCloud so the next
            // backup uploads a complete fresh copy instead of a delta. Pending deletion
            // queues are dropped too: the records they targeted no longer exist.
            //
            // Only once nothing failed. Records that survived an incomplete erase are
            // still out there, and a normal sync between here and the user's retry
            // would reconcile them against local data — while the UI has just said the
            // erase changed nothing locally.
            if result.failures.isEmpty {
                resetLocalCloudSyncBookkeeping()
            } else {
                AppLog.shared.iCloudSync(
                    "Kept local sync bookkeeping: \(result.failures.count) record(s) survived the erase",
                    level: .error
                )
            }

            if result.failures.isEmpty {
                await updateSyncStatus(.completed)
                AppLog.shared.iCloudSync("iCloud erase complete: \(result.recordsDeleted) records, \(result.zonesDeleted) custom zones")
            } else {
                await updateSyncStatus(.failed("Erase finished with \(result.failures.count) failures"))
                AppLog.shared.iCloudSync("iCloud erase finished with \(result.failures.count) failures", level: .error)
            }

            return result
        } catch {
            await updateSyncStatus(.failed(error.localizedDescription))
            AppLog.shared.iCloudSync("iCloud erase failed: \(error.localizedDescription)", level: .error)
            throw error
        }
    }

    /// Collects the IDs of every record in the private default zone. No field
    /// values are requested, so CloudKit never downloads the audio assets attached
    /// to backup records just to enumerate them.
    private func defaultZoneRecordIDs() async throws -> [CKRecord.ID] {
        do {
            let recordIDs = try await cloudTransport.recordIDs(inZoneWith: CKRecordZone.default().zoneID)
            AppLog.shared.iCloudSync("Found \(recordIDs.count) records in the default zone to erase", level: .debug)
            return recordIDs
        } catch let error as CKError where error.isUnsupportedZoneChangeRequest {
            // The default zone cannot be enumerated by change token. The erase
            // still has its query sweep across every known record type, so this
            // must not abort the wipe.
            AppLog.shared.iCloudSync(
                "The default zone does not support change enumeration; " +
                "erasing from the per-type query sweep instead",
                level: .debug
            )
            return []
        }
    }

    /// Backstop for the change feed: queries each record type the app knows about.
    /// A type that was never created has no schema to query, which is not a failure
    /// for an erase, so *that* error is skipped.
    ///
    /// Nothing else may be. The default zone cannot enumerate changes, which makes
    /// this sweep the only way an erase finds anything: a throttled or refused
    /// query that is quietly skipped leaves those records in the account while the
    /// erase reports success and resets the local bookkeeping that would have
    /// found them again.
    private func queriedRecordIDsForKnownTypes() async throws -> [CKRecord.ID] {
        var recordIDs: [CKRecord.ID] = []

        for recordType in Self.allKnownCloudRecordTypes {
            let query = CKQuery(recordType: recordType, predicate: NSPredicate(value: true))
            do {
                var page = try await cloudTransport.records(
                    matching: query,
                    inZoneWith: nil,
                    desiredKeys: [],
                    resultsLimit: CKQueryOperation.maximumResults
                )
                while true {
                    recordIDs.append(contentsOf: page.matchResults.map { $0.0 })
                    guard let cursor = page.queryCursor else { break }
                    page = try await cloudTransport.records(
                        continuingMatchFrom: cursor,
                        desiredKeys: [],
                        resultsLimit: CKQueryOperation.maximumResults
                    )
                }
            } catch let error as CKError where Self.isAbsentRecordTypeDiagnostic(error) {
                // The type was never created in this container, so it holds nothing
                // to erase.
                AppLog.shared.iCloudSync("Erase sweep skipped \(recordType): no such record type", level: .debug)
            } catch let error as CKError where Self.isMissingQueryableIndexDiagnostic(error.localizedDescription) {
                // The records exist but cannot be listed. Erasing around them and
                // claiming success would leave the user's data in iCloud.
                throw Self.cloudBackupQueryableIndexError(recordType: recordType)
            }
        }

        return recordIDs
    }

    /// Deletes through the shared batch executor, which splits an oversized batch,
    /// retries only the IDs that failed, and treats an already-absent record as
    /// success.
    private func deleteCloudRecordsInBatches(
        _ recordIDs: [CKRecord.ID]
    ) async throws -> (deleted: Int, failures: [String]) {
        guard !recordIDs.isEmpty else { return (0, []) }

        let outcome = try await cloudExecutor.delete(recordIDs)
        recordMetrics(modify: outcome)

        var failures = outcome.failures.map { recordID, error in
            "\(recordID.recordName): \(error.localizedDescription)"
        }
        failures.append(contentsOf: outcome.deferred.map { recordID in
            "\(recordID.recordName): deferred by CloudKit"
        })

        return (outcome.deleted.count, failures.sorted())
    }

    /// Clears the local state that describes what already exists in iCloud. Local
    /// recordings, transcripts and summaries are untouched — only sync bookkeeping.
    private func resetLocalCloudSyncBookkeeping() {
        // The outbox goes first, and nothing else moves until it has. Clearing the
        // in-memory state before this and then returning early on failure left the
        // reset half applied: `activeManifestMigrationCompletedKey` still claimed
        // the manifest migration was done for a manifest the erase had just
        // deleted, so the next sync skipped re-seeding it.
        let didClearDurableOutbox = applyPendingCloudMutationChanges(
            "clear the durable iCloud mutation outbox after erase"
        ) { context in
            try PendingCloudMutationStore.removeAll(in: context)
        }
        guard didClearDurableOutbox else { return }

        clearSyncState()
        lastSyncDate = nil
        lastAutoBackupDate = nil
        pendingCloudReviewItems = []

        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "lastSyncDate")
        defaults.removeObject(forKey: Self.backupStateSignatureKey)
        defaults.removeObject(forKey: Self.activeManifestMigrationCompletedKey)
        defaults.removeObject(forKey: Self.quarantinedBackupRecordNamesKey)
        defaults.removeObject(forKey: Self.quarantinedLegacySummaryRecordNamesKey)
        defaults.removeObject(forKey: Self.pendingDeletionMarkersKey)
        defaults.removeObject(forKey: Self.pendingLocalOnlyRemovalsKey)
        defaults.removeObject(forKey: Self.pendingSummaryRemovalsKey)
        defaults.removeObject(forKey: Self.pendingTranscriptRemovalsKey)
        defaults.removeObject(forKey: Self.pendingImportedAudioRemovalsKey)
        // Every marker is gone with the erase; a new one must issue explicitly.
        defaults.removeObject(forKey: Self.issuedDeletionMarkerIdentitiesKey)
        // The erase emptied the account, so "no legacy records" is now trivially
        // true — but it is cleared rather than set, because the next sync should
        // establish that from a scan rather than inherit it from a wipe.
        defaults.removeObject(forKey: Self.legacySummaryRecordsAbsentAtKey)
    }

    // MARK: - Private Methods
}

// MARK: - Robust Backup Models

struct CloudBackupOptions: Sendable {
    var includeAudioFiles: Bool
    var includeSettings: Bool
    var includeSensitiveSettings: Bool
}

/// Outcome of a full erase of the app's private CloudKit database.
struct CloudEraseResult {
    var recordsDeleted: Int = 0
    var zonesDeleted: Int = 0
    /// Human-readable description of anything the server refused to delete.
    var failures: [String] = []
}

struct CloudBackupResult {
    var recordingsBackedUp: Int = 0
    var transcriptsBackedUp: Int = 0
    var summariesBackedUp: Int = 0
    var audioFilesBackedUp: Int = 0
    var audioFilesSkippedUnchanged: Int = 0
    /// Audio this run meant to upload and could not stage a copy of. The run is
    /// otherwise complete, but it must not be recorded as one.
    var audioFilesPendingRetry: Int = 0
    /// Subset of pending audio retries whose required staged bytes exceeded the
    /// capacity reported by the staging volume.
    var audioFilesDeferredForInsufficientSpace: Int = 0
    var settingsBackedUp: Bool = false
    var includedSensitiveSettings: Bool = false
    var wasSkippedNoChanges: Bool = false
}

struct CloudRestoreResult {
    var recordingsRestored: Int = 0
    /// Local rows left untouched because this device holds the newer edit.
    var localItemsKeptAsNewer: Int = 0
    var transcriptsRestored: Int = 0
    var summariesRestored: Int = 0
    var audioFilesRestored: Int = 0
    /// Audio whose cached asset could not be copied. The metadata still restored;
    /// the file did not, and one bad copy no longer fails the whole run.
    var audioFilesFailedToRestore: Int = 0
    var settingsRestored: Bool = false
    var includedSensitiveSettings: Bool = false
    var itemsHeldForReview: Int = 0
}

struct CloudReconcileResult {
    /// True when this request's work was covered by a run already in flight. The
    /// zeroed counts below are not evidence that there was nothing to do.
    var wasCoalescedIntoRunningSync = false
    /// Set when CloudKit asked for a backoff longer than a foreground wait.
    var wasDeferredUntil: Date?
    var backupResult = CloudBackupResult()
    var restoreResult = CloudRestoreResult()
    var deletedLocalRecordings: Int = 0
    var deletedCloudRecords: Int = 0
    /// Items kept because they changed here after another device deleted them.
    var revivedLocalItems: Int = 0
    /// Duplicate local rows removed because a newer row for the same recording won.
    var prunedDuplicateItems: Int = 0
}

/// Outcome of replaying every iCloud deletion marker against this device.
struct DeletionMarkerApplication {
    var deletedLocalItems: Int = 0
    var deletedCloudRecords: Int = 0
    /// Cloud records kept but rewritten, because they referenced something this
    /// run deleted. Counted apart from `deletedCloudRecords`: a record that was
    /// saved is not a record that was removed, and the removal count is shown to
    /// the user.
    var clearedCloudReferences: Int = 0
    var revivedLocally: Int = 0
    /// Imported-audio removals whose local file cleanup failed. The restore leg
    /// must not turn the same marker into a second, unconditional URL clear.
    var importedAudioRemovalsFailed = Set<UUID>()

    var didChangeAnything: Bool {
        deletedLocalItems > 0 || deletedCloudRecords > 0
            || clearedCloudReferences > 0 || revivedLocally > 0
    }
}

/// What committing a `CloudDeletionPlan` actually did to CloudKit. Removals and
/// rewrites are counted apart because only the first is a deletion.
private struct CloudDeletionCommitResult {
    var removedRecords = 0
    var clearedReferences = 0
}

private struct CodableSettingsBackupPayload: Codable {
    let createdAt: Date
    let includesSensitiveValues: Bool
    let sourcePlatform: String?
    let values: [String: Data]
}

private struct BackupContentRecordsFromIndex {
    /// The manifest these records were named by. Held so a caller can tell a name
    /// the manifest still lists from one it never had.
    var manifest = CloudActiveManifest()
    /// False when the manifest was missing or written by an older schema.
    ///
    /// Not the same question as whether `manifest` is empty, and callers that
    /// conflated the two paid for it: a trusted manifest legitimately holds no
    /// transcripts until the first one is made, and reading that as "no manifest"
    /// put a full query scan on the routine path.
    var isTrusted = false
    var recordings: [CKRecord] = []
    var transcripts: [CKRecord] = []
    var summaries: [CKRecord] = []
}

private struct ActiveManifestRecordNames {
    var recordings = Set<String>()
    var transcripts = Set<String>()
    var summaries = Set<String>()
}

private struct CloudReviewItemBuilder {
    var recordingId: UUID?
    var title: String?
    var date: Date?
    var backupRecordNames = Set<String>()
    var legacySummaryRecordNames = Set<String>()
    var hasRecording = false
    var hasAudio = false
    var hasTranscript = false
    var hasSummary = false
    var sourceDeviceIdentifier: String?

    var stableId: String {
        recordingId?.uuidString ??
            backupRecordNames.sorted().first ??
            legacySummaryRecordNames.sorted().first ??
            UUID().uuidString
    }

    func makeItem() -> CloudReviewItem {
        CloudReviewItem(
            id: stableId,
            recordingId: recordingId,
            title: title?.isEmpty == false ? title! : "Cloud item",
            date: date,
            backupRecordNames: backupRecordNames.sorted(),
            legacySummaryRecordNames: legacySummaryRecordNames.sorted(),
            hasRecording: hasRecording,
            hasAudio: hasAudio,
            hasTranscript: hasTranscript,
            hasSummary: hasSummary,
            sourceDeviceIdentifier: sourceDeviceIdentifier
        )
    }
}

private struct BackupIdentifierFixupResult {
    var recordingsAssigned: Int = 0
    var transcriptsAssigned: Int = 0
    var summariesAssigned: Int = 0

    var totalAssigned: Int {
        recordingsAssigned + transcriptsAssigned + summariesAssigned
    }
}

private struct LatestPerRecordingResolution {
    var keptRecords: [CKRecord] = []
    var loserRecordIDs: [CKRecord.ID] = []
}

struct CloudBackupSourceSelection {
    let recordings: [RecordingEntry]
    let transcripts: [TranscriptEntry]
    let summaries: [SummaryEntry]
    let excludedRecordingIds: Set<UUID>
    /// Older duplicate rows for a recording that already has a newer transcript or
    /// summary. Never uploaded, so the cloud copy stops churning.
    var supersededTranscripts: [TranscriptEntry] = []
    var supersededSummaries: [SummaryEntry] = []
}

// MARK: - Robust iCloud Backup Extension

extension iCloudStorageManager {
    private static let backupRecordingRecordType = "CD_BackupRecording"
    private static let backupTranscriptRecordType = "CD_BackupTranscript"
    private static let backupSummaryRecordType = "CD_BackupSummary"
    private static let backupSettingsRecordType = "CD_BackupSettings"
    private static let backupContentIndexRecordType = "CD_BackupContentIndex"
    private static let backupDeletionRecordType = "CD_BackupDeletion"
    private static let missingProductionSchemaErrorCode = 4011
    private static let backupSettingsRecordName = "settings"
    private static let backupContentIndexRecordName = "content_index"
    private static let backupSchemaVersion = 1
    private static let activeManifestSchemaVersion = 2
    private static let backupStateSignatureKey = "iCloudBackupStateSignatureV1"
    private static let activeManifestMigrationCompletedKey = "iCloudActiveManifestMigrationCompletedV2"

    private static var currentSettingsPlatform: String {
#if os(macOS)
        return "macOS"
#else
        return "iOS"
#endif
    }

    private static let ollamaSettingsKeys: Set<String> = [
        "ollamaServerURL",
        "ollamaPort",
        "ollamaModelName",
        "ollamaMaxTokens",
        "ollamaTemperature",
        "ollamaContextTokens",
        "enableOllama"
    ]

    // SelectedAIEngine is deliberately absent: rejecting it whenever the backup
    // crossed platforms also dropped engines valid on both. resolveRestoredEngineSelection
    // judges that key per engine instead.
    private static let platformSpecificSettingsKeys: Set<String> = ollamaSettingsKeys
    private static let quarantinedBackupRecordNamesKey = "iCloudQuarantinedBackupRecordNamesV2"
    private static let quarantinedLegacySummaryRecordNamesKey = "iCloudQuarantinedLegacySummaryRecordNamesV2"
    private static let pendingDeletionMarkersKey = "iCloudPendingDeletionMarkersV1"
    private static let pendingLocalOnlyRemovalsKey = "iCloudPendingLocalOnlyRemovalsV1"
    private static let pendingSummaryRemovalsKey = "iCloudPendingSummaryRemovalsV1"
    private static let pendingTranscriptRemovalsKey = "iCloudPendingTranscriptRemovalsV1"
    private static let pendingImportedAudioRemovalsKey = "iCloudPendingImportedAudioRemovalsV1"
    private static let backupRecordingRecordPrefix = "backup_recording_"
    private static let backupTranscriptRecordPrefix = "backup_transcript_"
    private static let backupSummaryRecordPrefix = "backup_summary_"
    private static let backupDeletionRecordPrefix = "backup_deletion_"
    private static let backupTranscriptDeletionRecordPrefix = "backup_deletion_transcript_"
    private static let backupSummaryDeletionRecordPrefix = "backup_deletion_summary_"
    private static let backupImportedAudioDeletionRecordPrefix = "backup_deletion_importedaudio_"
    /// The record names `content_index` is authoritative for. Deliberately excludes
    /// the deletion prefixes: markers are not indexed, and must never be filtered
    /// against the manifest.
    private static let manifestManagedRecordPrefixes = [
        backupRecordingRecordPrefix,
        backupTranscriptRecordPrefix,
        backupSummaryRecordPrefix
    ]

    private struct PendingCloudDeletionMarker: Codable, Equatable {
        let recordingId: UUID
        var transcriptIds: [UUID]
        var summaryIds: [UUID]
        let requestedAt: Date
    }

    private struct PendingLocalOnlyCloudRemoval: Codable, Equatable {
        let recordingId: UUID
        let requestedAt: Date
    }

    private struct PendingTranscriptCloudRemoval: Codable, Equatable {
        let transcriptId: UUID
        var recordingId: UUID?
        let requestedAt: Date
    }

    private struct PendingSummaryCloudRemoval: Codable, Equatable {
        let summaryId: UUID
        var recordingId: UUID?
        let requestedAt: Date
    }

    private struct PendingImportedAudioRemoval: Codable, Equatable {
        let recordingId: UUID
        let requestedAt: Date
    }

    /// Ids other devices have tombstoned. Shared by every leg of one run.
    struct CloudDeletionTargets {
        var recordings = Set<UUID>()
        var transcripts = Set<UUID>()
        var summaries = Set<UUID>()
        /// Recordings whose imported audio was deleted. Deliberately kept apart from
        /// `recordings`: the backup leg filters its source lists by that set, and an
        /// audio removal must leave the recording and its summary in the backup.
        var importedAudioRecordings = Set<UUID>()
    }

    /// One read of the cloud state every deletion decision resolves against, taken
    /// once for a run instead of once per tombstone.
    private struct CloudDeletionWorkspace {
        var manifestRecords = BackupContentRecordsFromIndex()
        /// Empty unless the run needs them: legacy summary records have no manifest
        /// entry, so finding them costs a query scan.
        var legacySummaryRecords: [CKRecord] = []
    }

    /// The cloud mutations a set of deletions adds up to.
    ///
    /// Deletions are planned in memory against one snapshot and issued together: one
    /// batched delete, one manifest delta, one save for the relationships that had to
    /// be cleared. Issuing them per tombstone meant a manifest read and a legacy scan
    /// each time, and a phase whose cost grew with every delete the user had ever made.
    private struct CloudDeletionPlan {
        var recordIDsToDelete: Set<CKRecord.ID> = []
        /// Record ids named directly by a deletion request. These are preserved
        /// even when a trusted manifest is stale and does not list them yet.
        var explicitlyTargetedRecordIDs: Set<CKRecord.ID> = []
        /// Markers a later local edit withdrew. Kept apart from `recordIDsToDelete`
        /// because that set is filtered against the manifest before it is issued,
        /// and a marker is never indexed there — folding the two together would
        /// silently stop withdrawing tombstones the user's own edit had beaten.
        var markerIDsToWithdraw: Set<CKRecord.ID> = []
        /// Markers past the retention window, deleted only once everything else in
        /// the plan has succeeded. A marker is the only record other devices have
        /// of a delete they did not see, so it has to outlive the cleanup it
        /// authorises — see `commitDeletionPlan`.
        var expiredMarkerIDsToRetire: Set<CKRecord.ID> = []
        var recordingRecordNamesToUnindex: Set<String> = []
        var transcriptRecordNamesToUnindex: Set<String> = []
        var summaryRecordNamesToUnindex: Set<String> = []
        /// Transcript ids whose inbound references must be cleared from surviving records.
        var clearedTranscriptIds: Set<String> = []
        /// Summary ids whose inbound references must be cleared from surviving records.
        var clearedSummaryIds: Set<String> = []

        @MainActor
        func clearsTranscript(on record: CKRecord) -> Bool {
            guard let value = record[iCloudStorageManager.fieldTranscriptId] as? String else { return false }
            return clearedTranscriptIds.contains(value)
        }

        @MainActor
        func clearsSummary(on record: CKRecord) -> Bool {
            guard let value = record[iCloudStorageManager.fieldSummaryId] as? String else { return false }
            return clearedSummaryIds.contains(value)
        }
    }

    private static let fieldRecordingName = "recordingName"
    private static let fieldRecordingDate = "recordingDate"
    private static let fieldRecordingURL = "recordingURL"
    private static let fieldCreatedAt = "createdAt"
    private static let fieldLastModified = "lastModified"
    private static let fieldFileSize = "fileSize"
    private static let fieldDuration = "duration"
    private static let fieldAudioQuality = "audioQuality"
    private static let fieldTranscriptionStatus = "transcriptionStatus"
    private static let fieldSummaryStatus = "summaryStatus"
    private static let fieldTranscriptId = "transcriptId"
    private static let fieldSummaryId = "summaryId"
    private static let fieldLocationLatitude = "locationLatitude"
    private static let fieldLocationLongitude = "locationLongitude"
    private static let fieldLocationAccuracy = "locationAccuracy"
    private static let fieldLocationTimestamp = "locationTimestamp"
    private static let fieldLocationAddress = "locationAddress"
    private static let fieldDeviceIdentifier = "deviceIdentifier"

    private static let fieldAudioAsset = "audioAsset"
    private static let fieldAudioFileName = "audioFileName"
    private static let fieldAudioByteCount = "audioByteCount"
    private static let fieldAudioSignature = "audioSignature"

    private static let fieldRecordingId = "recordingId"
    private static let fieldEngine = "engine"
    private static let fieldProcessingTime = "processingTime"
    private static let fieldConfidence = "confidence"
    private static let fieldSegments = "segments"
    private static let fieldSpeakerMappings = "speakerMappings"
    private static let fieldSelectedRepresentation = "selectedRepresentation"

    private static let fieldSummaryText = "summary"
    private static let fieldTasks = "tasks"
    private static let fieldReminders = "reminders"
    private static let fieldTitles = "titles"
    private static let fieldContentType = "contentType"
    private static let fieldAIMethod = "aiMethod"
    private static let fieldGeneratedAt = "generatedAt"
    private static let fieldVersion = "version"
    private static let fieldWordCount = "wordCount"
    private static let fieldOriginalLength = "originalLength"
    private static let fieldCompressionRatio = "compressionRatio"

    private static let fieldSettingsPayload = "payload"
    private static let fieldSettingsIncludesSensitive = "includesSensitiveValues"
    private static let fieldSettingsSchemaVersion = "schemaVersion"
    private static let fieldSettingsUpdatedAt = "updatedAt"
    private static let fieldIndexRecordingRecordNames = "recordingRecordNames"
    private static let fieldIndexTranscriptRecordNames = "transcriptRecordNames"
    private static let fieldIndexSummaryRecordNames = "summaryRecordNames"
    private static let fieldManifestSchemaVersion = "manifestSchemaVersion"
    static let contentIndexConfiguration = CloudContentIndexCoordinator.Configuration(
        recordType: backupContentIndexRecordType,
        recordName: backupContentIndexRecordName,
        recordingNamesField: fieldIndexRecordingRecordNames,
        transcriptNamesField: fieldIndexTranscriptRecordNames,
        summaryNamesField: fieldIndexSummaryRecordNames,
        schemaVersionField: fieldSettingsSchemaVersion,
        manifestSchemaVersionField: fieldManifestSchemaVersion,
        updatedAtField: fieldSettingsUpdatedAt,
        deviceIdentifierField: fieldDeviceIdentifier,
        backupSchemaVersion: backupSchemaVersion,
        manifestSchemaVersion: activeManifestSchemaVersion
    )

    private static let fieldSyncLifecycle = "syncLifecycle"
    private static let fieldSyncSchemaVersion = "syncSchemaVersion"
    private static let fieldSyncUpdatedAt = "syncUpdatedAt"
    private static let fieldDeletedAt = "deletedAt"
    private static let syncLifecycleActive = "active"

    static let backedUpSettingsKeys: [String] = [
        "SelectedAIEngine",
        "selectedTranscriptionEngine",
        "showTranscriptionProgress",
        "summarizationTimeout",
        SummaryDetailLevel.storageKey,
        SummaryThinkingLevel.storageKey,
        "user_preference_time_format",
        AppAppearance.alwaysDarkKey,
        "WatchIntegrationEnabled",
        "WatchAutoSync",
        "WatchBatteryAware",
        "isLocationTrackingEnabled",
        "openAICompatibleModel",
        "openAICompatibleBaseURL",
        "openAICompatibleTemperature",
        "openAICompatibleMaxTokens",
        "enableOpenAICompatible",
        "openAICompatibleManualFormatOverride",
        "openAICompatibleManualFormat",
        "googleAIStudioModel",
        "googleAIStudioTemperature",
        "googleAIStudioMaxTokens",
        "enableGoogleAIStudio",
        "mistralBaseURL",
        "mistralModel",
        "mistralTemperature",
        "mistralMaxTokens",
        "enableMistralAI",
        "mistralSupportsJsonResponseFormat",
        "mistralTranscribeModel",
        "mistralTranscribeDiarize",
        "mistralTranscribeLanguage",
        "ollamaServerURL",
        "ollamaPort",
        "ollamaModelName",
        "ollamaMaxTokens",
        "ollamaTemperature",
        "ollamaContextTokens",
        "enableOllama",
        "enableWhisper",
        "whisperServerURL",
        "whisperPort",
        "whisperProtocol",
        FluidAudioModelInfo.SettingsKeys.localSpeakerLabelsEnabled,
        FluidAudioModelInfo.SettingsKeys.selectedLocalSpeakerLabelMethod,
        // On-device MLX configuration. Without the enable flag a restored
        // "MLX Swift" selection would leave the engine switched off, and
        // SummaryManager would silently fall back to some other engine while
        // the UI still shows On Device AI. The model id is restored through a
        // device-RAM clamp, see restoredValue(forKey:rawValue:).
        MLXSwiftSettingsKeys.enabled,
        MLXSwiftSettingsKeys.modelId,
        MLXSwiftSettingsKeys.maxTokens,
        MLXSwiftSettingsKeys.temperature,
        MLXSwiftSettingsKeys.topK,
        MLXSwiftSettingsKeys.topP,
        MLXSwiftSettingsKeys.repetitionPenalty,
        // Beta: the user's summary prompts and the default for new summaries
        // follow them to their other devices, with the switches that gate them.
        SummaryPromptLibrary.storageKey,
        SummaryPromptLibrary.defaultPromptIDKey
    ] + MLXSampling.backupKeys + BetaFeatures.allStorageKeys

    private static let sensitiveSettingKeyFragments: [String] = [
        "apikey",
        "secret",
        "credentials",
        "accesskey"
    ]

    /// Keys that exactly match known credential/token settings (avoids false
    /// positives on configuration keys like "*MaxTokens").
    private static let sensitiveSettingExactSuffixes: [String] = [
        "token",
        "accesstoken",
        "refreshtoken",
        "bearertoken",
        "authtoken"
    ]

    /// CloudKit private database already provides built-in encryption at rest and in transit.
    /// No app-managed encryption key is required for current backups.
    func canEncryptSensitiveSettingsBackup() -> Bool {
        return true
    }

    /// One cloud read per run, shared by every leg that needs to know what the
    /// cloud currently holds.
    struct BackupCloudSnapshot {
        var recordings: [CKRecord.ID: CKRecord] = [:]
        var transcripts: [CKRecord.ID: CKRecord] = [:]
        var summaries: [CKRecord.ID: CKRecord] = [:]
        var manifest = CloudActiveManifest()
        /// False when the manifest was missing or written by an older schema. The
        /// snapshot is then only what this device already knew to ask for, which
        /// says nothing about what else is in the cloud.
        var manifestWasTrusted = false

        func record(for recordID: CKRecord.ID) -> CKRecord? {
            recordings[recordID] ?? transcripts[recordID] ?? summaries[recordID]
        }

        /// Folds this run's own writes in, so the leg that reads the snapshot next
        /// sees what the cloud holds now rather than what it held before the save.
        mutating func apply(saved: [CKRecord], deleted: [CKRecord.ID]) {
            for record in saved {
                switch record.recordType {
                case iCloudStorageManager.backupRecordingRecordType:
                    recordings[record.recordID] = record
                case iCloudStorageManager.backupTranscriptRecordType:
                    transcripts[record.recordID] = record
                case iCloudStorageManager.backupSummaryRecordType:
                    summaries[record.recordID] = record
                default:
                    continue
                }
            }
            for recordID in deleted {
                recordings.removeValue(forKey: recordID)
                transcripts.removeValue(forKey: recordID)
                summaries.removeValue(forKey: recordID)
            }
        }

        /// Discards records the settled manifest no longer lists. A manifest write
        /// that was conflict-rebased comes back naming what another device left
        /// behind, which can be less than this run set out to claim; the leg that
        /// reads the snapshot next must not restore an entry that device removed.
        mutating func dropRecordsTheManifestNoLongerNames() {
            recordings = recordings.filter { manifest.recordings.contains($0.key.recordName) }
            transcripts = transcripts.filter { manifest.transcripts.contains($0.key.recordName) }
            summaries = summaries.filter { manifest.summaries.contains($0.key.recordName) }
        }
    }

    /// Everything a content-changing operation must know before it writes: what
    /// other devices have deleted, and what the manifest says is live. Computed
    /// once per run and handed to both the backup and restore legs, because doing
    /// it per leg meant flushing, applying, and refetching the same tombstones
    /// three and four times in a single reconcile.
    struct CloudSyncPreflight {
        var deletionTargets = CloudDeletionTargets()
        var markerApplication = DeletionMarkerApplication()
    }

    /// What the backup leg produced, including the cloud snapshot it read. The
    /// restore leg reuses that snapshot rather than reading the same records again.
    struct CloudBackupLegOutcome {
        var result = CloudBackupResult()
        var snapshot: BackupCloudSnapshot?
    }

    /// Recording fields worth reading during metadata sync. `audioAsset` is
    /// deliberately absent: fetching it downloads every backed-up audio file, and
    /// metadata sync has to succeed whether or not audio does. A recording that
    /// turns out to need saving is refetched in full first, so a partial record is
    /// never written back over a complete one.
    static let recordingMetadataKeys: [CKRecord.FieldKey] = [
        fieldRecordingName,
        fieldRecordingDate,
        fieldRecordingURL,
        fieldCreatedAt,
        fieldLastModified,
        fieldFileSize,
        fieldDuration,
        fieldAudioQuality,
        fieldTranscriptionStatus,
        fieldSummaryStatus,
        fieldTranscriptId,
        fieldSummaryId,
        fieldLocationLatitude,
        fieldLocationLongitude,
        fieldLocationAccuracy,
        fieldLocationTimestamp,
        fieldLocationAddress,
        fieldDeviceIdentifier,
        fieldAudioFileName,
        fieldAudioByteCount,
        fieldAudioSignature,
        fieldSyncLifecycle,
        fieldSyncSchemaVersion,
        fieldSyncUpdatedAt
    ]

    /// Everything the deletion planners read, and nothing else.
    ///
    /// The planners look at exactly three scalars: `recordingId`, to find the
    /// transcripts and summaries hanging off a deleted recording, and `transcriptId`
    /// / `summaryId`, to find the recordings still pointing at deleted content.
    /// Fetching whole records for that pulled every transcript body, every summary
    /// body, and — because nothing excluded them — every recording's `audioAsset`
    /// down the wire on every routine sync, to read one string from each. It made
    /// `applyInboundTombstones` the most expensive phase of a run, several times the
    /// cost of fetching the entire cloud snapshot.
    ///
    /// Safe to fetch partially because nothing writes these records back. Paths that
    /// save a recording or summary — clearing a reference to deleted content —
    /// refetch them in full first, in `applyDeletionPlan`.
    static let deletionWorkspaceKeys: [CKRecord.FieldKey] = [
        fieldRecordingId,
        fieldTranscriptId,
        fieldSummaryId,
        fieldSyncLifecycle,
        fieldSyncSchemaVersion
    ]

    func backupAllDataToiCloud(
        appCoordinator: AppDataCoordinator,
        options: CloudBackupOptions
    ) async throws -> CloudBackupResult {
        guard isEnabled else {
            throw NSError(
                domain: "iCloudStorageManager",
                code: 4001,
                userInfo: [NSLocalizedDescriptionKey: "Enable iCloud Sync before backing up."]
            )
        }
        var result = CloudBackupResult()
        isUserTransferWaitingForRunningSync = operationCoordinator.isRunning
        defer { isUserTransferWaitingForRunningSync = false }
        try await operationCoordinator.submit(
            intent: .seedFromThisDevice,
            allowJoiningRunningOperation: false,
            // This caller reads its result out of the closure below.
            coalescesWithEquivalentRequests: false
        ) { [weak self] in
            guard let self else { return }
            self.isUserTransferWaitingForRunningSync = false
            result = try await self.performManualBackup(appCoordinator: appCoordinator, options: options)
        }
        return result
    }

    private func performManualBackup(
        appCoordinator: AppDataCoordinator,
        options: CloudBackupOptions
    ) async throws -> CloudBackupResult {
        isManualCloudTransferInProgress = true
        defer { isManualCloudTransferInProgress = false }

        let recorder = beginRun(reason: .manualBackup, intent: .seedFromThisDevice)
        do {
            try await validateiCloudAccountAvailability()
            await MainActor.run {
                self.syncStatus = .syncing
                self.lastError = nil
            }

            let preflight = try await performDeletionPreflight(
                appCoordinator: appCoordinator,
                recorder: recorder
            )
            let result = try await performBackup(
                appCoordinator: appCoordinator,
                options: options,
                preflight: preflight,
                recorder: recorder
            ).result

            await MainActor.run {
                self.lastSyncDate = Date()
                UserDefaults.standard.set(self.lastSyncDate, forKey: "lastSyncDate")
                self.syncStatus = .completed
                self.lastError = nil
            }
            recorder?.finish(result.wasSkippedNoChanges ? .skippedNoChanges : .succeeded)
            return result
        } catch {
            if error is CloudSyncLocalRemovalError {
                scheduleDeferredSyncRetry(
                    until: syncClock.now.addingTimeInterval(1),
                    appCoordinator: appCoordinator,
                    reason: .userDeletion,
                    afterLocalRemoval: true
                )
            }
            recorder?.finish(.failed)
            await MainActor.run {
                self.syncStatus = .failed(error.localizedDescription)
                self.lastError = error.localizedDescription
            }
            throw error
        }
    }

    /// The backup leg proper.
    ///
    /// Shape of a run: read the manifest and one snapshot of the records it names,
    /// decide every winner in memory, then issue one batched save and one batched
    /// delete. Nothing here reads a record back to count it, and nothing walks a
    /// collection one CloudKit request at a time.
    func performBackup(
        appCoordinator: AppDataCoordinator,
        options: CloudBackupOptions,
        preflight: CloudSyncPreflight,
        recorder: CloudSyncRunRecorder?
    ) async throws -> CloudBackupLegOutcome {
        var result = CloudBackupResult()
        let deletionTargets = preflight.deletionTargets
        let importedAudioDeletionTargetIds = deletionTargets.importedAudioRecordings

        recorder?.begin(.readLocalState)
        let backupSourceSelection = try Self.backupSourceSelection(from: appCoordinator.coreDataManager)
        let excludedRecordingIds = backupSourceSelection.excludedRecordingIds
        let recordings = backupSourceSelection.recordings.filter { recording in
            guard let recordingId = recording.id else { return true }
            return !deletionTargets.recordings.contains(recordingId)
        }
        let transcripts = backupSourceSelection.transcripts.filter { transcript in
            guard let transcriptId = transcript.id else { return true }
            if deletionTargets.transcripts.contains(transcriptId) {
                return false
            }
            return transcript.recordingId.map { !deletionTargets.recordings.contains($0) } ?? true
        }
        let summaries = backupSourceSelection.summaries.filter { summary in
            guard let summaryId = summary.id else { return true }
            if deletionTargets.summaries.contains(summaryId) {
                return false
            }
            return summary.recordingId.map { !deletionTargets.recordings.contains($0) } ?? true
        }
        AppLog.shared.iCloudSync(
            "Backup source counts - recordings: \(recordings.count), " +
            "transcripts: \(transcripts.count), summaries: \(summaries.count), " +
            "local-only recordings skipped: \(excludedRecordingIds.count)",
            level: .debug
        )

        let idFixup = try ensureBackupIdentifiers(
            recordings: recordings,
            transcripts: transcripts,
            summaries: summaries
        )
        if idFixup.totalAssigned > 0 {
            AppLog.shared.iCloudSync(
                "Assigned missing backup IDs - recordings: \(idFixup.recordingsAssigned), " +
                "transcripts: \(idFixup.transcriptsAssigned), summaries: \(idFixup.summariesAssigned)",
                level: .debug
            )
        }

        let currentBackupStateSignature = await computeBackupStateSignature(
            recordings: recordings,
            transcripts: transcripts,
            summaries: summaries,
            options: options
        )
        // Capture removal operations before any network work. A failed outbox
        // read is a sync failure, not an empty queue: proceeding would allow a locally deleted recording or
        // imported asset to be published again. Keep the complete mutation
        // snapshots so the final acknowledgement fences the exact operation that
        // this run observed, including its local acknowledgement ID.
        let pendingMutations = try readPendingCloudMutations()
        let validateRemovals: @MainActor () throws -> Void = { [self] in
            try validatePendingRemovals(against: pendingMutations)
        }
        let pendingImportedAudioMutations = pendingMutations.filter {
            $0.kind == .importedAudioRemoval
        }
        let pendingImportedAudioRecordingIds = Set(
            pendingImportedAudioMutations.map(\.targetId)
        )
        if activeManifestMigrationCompleted,
           pendingImportedAudioRecordingIds.isEmpty,
           UserDefaults.standard.string(forKey: Self.backupStateSignatureKey) == currentBackupStateSignature {
            let hasCloudContentBackup = try await cloudHasAnyContentBackupRecord()
            if hasCloudContentBackup {
                result.wasSkippedNoChanges = true
                return CloudBackupLegOutcome(result: result, snapshot: nil)
            } else {
                AppLog.shared.iCloudSync(
                    "Local backup signature matched but cloud content backup is empty. " +
                    "Forcing full upload to seed this CloudKit environment."
                )
            }
        }

        // MARK: One snapshot

        recorder?.begin(.fetchCloudSnapshot)
        let localRecordingRecordNames = Set(recordings.compactMap { recording in
            recording.id.map { makeBackupRecordName(prefix: Self.backupRecordingRecordPrefix, id: $0) }
        })
        let localTranscriptRecordNames = Set(transcripts.compactMap { transcript in
            transcript.id.map { makeBackupRecordName(prefix: Self.backupTranscriptRecordPrefix, id: $0) }
        })
        let localSummaryRecordNames = Set(summaries.compactMap { summary in
            summary.id.map { makeBackupRecordName(prefix: Self.backupSummaryRecordPrefix, id: $0) }
        })
        // Recordings the user marked "Keep on This Device" still need their cloud
        // copies found so they can be removed.
        let excludedRecordingRecordNames = Set(excludedRecordingIds.map {
            makeBackupRecordName(prefix: Self.backupRecordingRecordPrefix, id: $0)
        })

        let manifestState = try await contentIndexCoordinator.fetchManifestState()
        let snapshot = try await fetchBackupCloudSnapshot(
            manifest: manifestState.manifest,
            manifestWasTrusted: manifestState.isTrusted,
            recordingRecordNames: localRecordingRecordNames.union(excludedRecordingRecordNames),
            transcriptRecordNames: localTranscriptRecordNames,
            summaryRecordNames: localSummaryRecordNames
        )

        // MARK: Resolve winners in memory

        recorder?.begin(.resolveWinners)

        var recordsToSave: [CKRecord] = []
        var recordIDsToDelete: [CKRecord.ID] = []
        var manifestDelta = ManifestDelta()
        var recordingsNeedingUpload: [(recording: RecordingEntry, recordID: CKRecord.ID)] = []
        var recordingsNeedingAudioOnly: [(recording: RecordingEntry, recordID: CKRecord.ID)] = []

        // Local-only recordings: withdraw whatever the cloud still holds for them.
        for recordID in snapshot.recordings.keys {
            guard let recordingId = decodeBackupRecordUUID(
                recordName: recordID.recordName,
                prefix: Self.backupRecordingRecordPrefix
            ), excludedRecordingIds.contains(recordingId) else { continue }
            recordIDsToDelete.append(recordID)
            manifestDelta.removeRecordings.insert(recordID.recordName)
        }
        for (recordID, record) in snapshot.transcripts
        where backupRecordBelongsToExcludedRecording(record, excludedRecordingIds: excludedRecordingIds) {
            recordIDsToDelete.append(recordID)
            manifestDelta.removeTranscripts.insert(recordID.recordName)
        }
        for (recordID, record) in snapshot.summaries
        where backupRecordBelongsToExcludedRecording(record, excludedRecordingIds: excludedRecordingIds) {
            recordIDsToDelete.append(recordID)
            manifestDelta.removeSummaries.insert(recordID.recordName)
        }

        for recording in recordings {
            guard let recordingId = recording.id else { continue }
            let recordID = CKRecord.ID(
                recordName: makeBackupRecordName(prefix: Self.backupRecordingRecordPrefix, id: recordingId)
            )
            let existingRecord = snapshot.recordings[recordID]
            let hasImportedAudioRemoval = pendingImportedAudioRecordingIds.contains(recordingId)
                || importedAudioDeletionTargetIds.contains(recordingId)

            if let existingRecord,
               !Self.shouldUploadLocalVersion(
                   localTimestamp: localRecordingContentTimestamp(recording),
                   cloudTimestamp: backupRecordContentTimestamp(
                       existingRecord,
                       keys: Self.recordingContentTimestampKeys
                   )
               ) {
                // Another device holds a newer edit. Leave its fields alone and let
                // the restore leg bring them down, but still upload audio it has
                // never seen.
                if hasImportedAudioRemoval {
                    // The field-level delete still has to be applied, but it must
                    // not overwrite a newer name, relationship, or processing
                    // state from another device. The write leg refetches this
                    // record and clears only its audio fields below.
                    recordingsNeedingUpload.append((recording, recordID))
                } else if options.includeAudioFiles, existingRecord[Self.fieldAudioSignature] == nil {
                    recordingsNeedingAudioOnly.append((recording, recordID))
                }
                if isActiveBackupRecord(existingRecord) {
                    manifestDelta.addRecordings.insert(recordID.recordName)
                }
                AppLog.shared.iCloudSync(
                    "Kept newer iCloud version of recording \(recordingId.uuidString)",
                    level: .debug
                )
                result.recordingsBackedUp += 1
                continue
            }

            var changed = existingRecord == nil
            let probe = existingRecord
                ?? CKRecord(recordType: Self.backupRecordingRecordType, recordID: recordID)
            applyRecordingFields(recording, to: probe, changed: &changed)
            if hasImportedAudioRemoval {
                clearImportedAudioFields(on: probe, changed: &changed)
            }
            if changed {
                recordingsNeedingUpload.append((recording, recordID))
            } else if options.includeAudioFiles,
                      !hasImportedAudioRemoval,
                      existingRecord?[Self.fieldAudioSignature] == nil {
                recordingsNeedingAudioOnly.append((recording, recordID))
            }
            manifestDelta.addRecordings.insert(recordID.recordName)
            result.recordingsBackedUp += 1
        }

        for transcript in transcripts {
            guard let transcriptId = transcript.id else { continue }
            let recordID = CKRecord.ID(
                recordName: makeBackupRecordName(prefix: Self.backupTranscriptRecordPrefix, id: transcriptId)
            )
            let existingRecord = snapshot.transcripts[recordID]

            if let existingRecord,
               !Self.shouldUploadLocalVersion(
                   localTimestamp: localTranscriptContentTimestamp(transcript),
                   cloudTimestamp: backupRecordContentTimestamp(
                       existingRecord,
                       keys: Self.transcriptContentTimestampKeys
                   )
               ) {
                // Another device holds a newer transcript for this id; the restore
                // leg brings it down rather than this device overwriting it.
                if isActiveBackupRecord(existingRecord) {
                    manifestDelta.addTranscripts.insert(recordID.recordName)
                }
                AppLog.shared.iCloudSync(
                    "Kept newer iCloud version of transcript \(transcriptId.uuidString)",
                    level: .debug
                )
                result.transcriptsBackedUp += 1
                continue
            }

            var changed = existingRecord == nil
            let record = existingRecord
                ?? CKRecord(recordType: Self.backupTranscriptRecordType, recordID: recordID)
            applyTranscriptFields(transcript, to: record, changed: &changed)
            if changed {
                recordsToSave.append(record)
            }
            manifestDelta.addTranscripts.insert(recordID.recordName)
            result.transcriptsBackedUp += 1
        }

        for summary in summaries {
            guard let summaryId = summary.id else { continue }
            let recordID = CKRecord.ID(
                recordName: makeBackupRecordName(prefix: Self.backupSummaryRecordPrefix, id: summaryId)
            )
            let existingRecord = snapshot.summaries[recordID]

            if let existingRecord,
               !Self.shouldUploadLocalVersion(
                   localTimestamp: localSummaryContentTimestamp(summary),
                   cloudTimestamp: backupRecordContentTimestamp(
                       existingRecord,
                       keys: Self.summaryContentTimestampKeys
                   )
               ) {
                // Another device regenerated this summary more recently.
                if isActiveBackupRecord(existingRecord) {
                    manifestDelta.addSummaries.insert(recordID.recordName)
                }
                AppLog.shared.iCloudSync(
                    "Kept newer iCloud version of summary \(summaryId.uuidString)",
                    level: .debug
                )
                result.summariesBackedUp += 1
                continue
            }

            var changed = existingRecord == nil
            let record = existingRecord
                ?? CKRecord(recordType: Self.backupSummaryRecordType, recordID: recordID)
            applySummaryFields(summary, to: record, changed: &changed)
            if changed {
                recordsToSave.append(record)
            }
            manifestDelta.addSummaries.insert(recordID.recordName)
            result.summariesBackedUp += 1
        }

        // MARK: Write

        recorder?.begin(.writeContent)

        // Only recordings that are actually being written are refetched in full,
        // and only then does their audio asset come back down with them.
        let staging = assetStagingFactory(recorder?.runIdentifier ?? UUID().uuidString)
        defer { staging.cleanUp() }

        // Every staged copy is held until this run's `defer`, so the peak is the
        // whole changed set unless something bounds it. Past the budget the
        // remaining recordings upload metadata and leave the audio owed.
        let availableStagingCapacity = availableStagingCapacity()
        let stagingByteBudget = CloudAudioAssetPolicy.stagingByteBudget(
            availableCapacity: availableStagingCapacity
        )
        var stagedAudioBytes: Int64 = 0

        // Only records the cloud already holds need the full refetch; a recording
        // being uploaded for the first time has nothing to preserve.
        let recordIDsNeedingFullFetch = (recordingsNeedingUpload.map(\.recordID) +
            recordingsNeedingAudioOnly.map(\.recordID))
            .filter { snapshot.recordings[$0] != nil }
        let recordingRecordsToWrite = try await fullRecordingRecords(for: recordIDsNeedingFullFetch)

        // Records another device won between the snapshot and the refetch. They are
        // what the cloud holds now, so the restore leg gets them rather than the
        // local copy this leg set out to upload.
        var remoteWinnersFoundWhileWriting: [CKRecord] = []

        for entry in recordingsNeedingUpload {
            guard Self.isLiveManagedObject(entry.recording) else {
                dropDeletedRecordingFromRun(
                    entry.recordID,
                    manifestDelta: &manifestDelta,
                    result: &result
                )
                continue
            }
            let hasImportedAudioRemoval = entry.recording.id.map { recordingId in
                pendingImportedAudioRecordingIds.contains(recordingId)
                    || importedAudioDeletionTargetIds.contains(recordingId)
            } ?? false
            let record = recordingRecordsToWrite[entry.recordID]
                ?? CKRecord(recordType: Self.backupRecordingRecordType, recordID: entry.recordID)

            // The refetch reads the record again, and with it a fresh change tag.
            // If another device wrote in the meantime, applying our fields now would
            // save cleanly over the newer edit — no `serverRecordChanged` to catch
            // it, because the tag we hold is the one that edit produced. Arbitrate
            // once more against what actually came back.
            if let refetched = recordingRecordsToWrite[entry.recordID],
               !Self.shouldUploadLocalVersion(
                   localTimestamp: localRecordingContentTimestamp(entry.recording),
                   cloudTimestamp: backupRecordContentTimestamp(
                       refetched,
                       keys: Self.recordingContentTimestampKeys
                   )
               ) {
                // A queued audio removal is an explicit user deletion, so it still has
                // to land even though the other device's metadata wins. Clear the audio
                // on *their* record rather than falling through to `applyRecordingFields`,
                // which would put this device's stale name, dates, location, and
                // processing state over the newer edit merely to drop the audio.
                if hasImportedAudioRemoval {
                    var changed = false
                    // The newer cloud version wins for metadata. Imported-audio
                    // deletion is field-level here, so preserve its recordingURL
                    // and relationships while clearing the asset fields.
                    clearAudioBackupFields(on: refetched, changed: &changed)
                    if changed {
                        AppLog.shared.iCloudSync(
                            "Another device wrote this recording while the run was in flight; "
                            + "keeping its version and clearing only the removed audio",
                            level: .debug
                        )
                        recordsToSave.append(refetched)
                        continue
                    }
                }

                AppLog.shared.iCloudSync(
                    "Another device wrote this recording while the run was in flight; keeping its version",
                    level: .debug
                )
                remoteWinnersFoundWhileWriting.append(refetched)
                continue
            }

            var changed = recordingRecordsToWrite[entry.recordID] == nil
            applyRecordingFields(entry.recording, to: record, changed: &changed)
            if options.includeAudioFiles, !hasImportedAudioRemoval {
                if await attachAudioBackupIfNeeded(
                    recording: entry.recording,
                    to: record,
                    appCoordinator: appCoordinator,
                    staging: staging,
                    includeAudioFiles: options.includeAudioFiles,
                    recorder: recorder,
                    stagingByteBudget: stagingByteBudget,
                    availableStagingCapacity: availableStagingCapacity,
                    stagedBytes: &stagedAudioBytes,
                    result: &result,
                    changed: &changed
                ) {
                    result.audioFilesBackedUp += 1
                }
            }
            if hasImportedAudioRemoval {
                clearImportedAudioFields(on: record, changed: &changed)
            }
            recordsToSave.append(record)
        }

        for entry in recordingsNeedingAudioOnly {
            guard Self.isLiveManagedObject(entry.recording) else {
                dropDeletedRecordingFromRun(
                    entry.recordID,
                    manifestDelta: &manifestDelta,
                    result: &result
                )
                continue
            }
            guard let record = recordingRecordsToWrite[entry.recordID] else { continue }
            let hasImportedAudioRemoval = entry.recording.id.map { recordingId in
                pendingImportedAudioRecordingIds.contains(recordingId)
                    || importedAudioDeletionTargetIds.contains(recordingId)
            } ?? false
            var changed = false
            if !hasImportedAudioRemoval,
               await attachAudioBackupIfNeeded(
                recording: entry.recording,
                to: record,
                appCoordinator: appCoordinator,
                staging: staging,
                includeAudioFiles: options.includeAudioFiles,
                recorder: recorder,
                stagingByteBudget: stagingByteBudget,
                availableStagingCapacity: availableStagingCapacity,
                stagedBytes: &stagedAudioBytes,
                result: &result,
                changed: &changed
            ) {
                result.audioFilesBackedUp += 1
            }
            if hasImportedAudioRemoval {
                clearImportedAudioFields(on: record, changed: &changed)
            }
            if changed {
                recordsToSave.append(record)
            }
        }

        // Keep only the newest transcript and summary per recording in the cloud.
        // The snapshot already holds every candidate, so this costs no extra reads.
        let removedSoFar = Set(recordIDsToDelete)
        let transcriptCandidates = mergedRecords(
            snapshot.transcripts,
            with: recordsToSave,
            ofType: Self.backupTranscriptRecordType
        ).filter { !removedSoFar.contains($0.recordID) }
        let transcriptResolution = resolveLatestRecordsPerRecording(
            transcriptCandidates,
            recordingIdField: Self.fieldRecordingId,
            timestampKeys: [Self.fieldLastModified, Self.fieldCreatedAt]
        )
        if !transcriptResolution.loserRecordIDs.isEmpty {
            recordIDsToDelete.append(contentsOf: transcriptResolution.loserRecordIDs)
            for recordID in transcriptResolution.loserRecordIDs {
                manifestDelta.removeTranscripts.insert(recordID.recordName)
            }
            AppLog.shared.iCloudSync(
                "Removed \(transcriptResolution.loserRecordIDs.count) older transcript backup records",
                level: .debug
            )
        }

        let summaryCandidates = mergedRecords(
            snapshot.summaries,
            with: recordsToSave,
            ofType: Self.backupSummaryRecordType
        ).filter { !removedSoFar.contains($0.recordID) }
        let summaryResolution = resolveLatestRecordsPerRecording(
            summaryCandidates,
            recordingIdField: Self.fieldRecordingId,
            timestampKeys: [Self.fieldLastModified, Self.fieldGeneratedAt, Self.fieldCreatedAt]
        )
        if !summaryResolution.loserRecordIDs.isEmpty {
            recordIDsToDelete.append(contentsOf: summaryResolution.loserRecordIDs)
            for recordID in summaryResolution.loserRecordIDs {
                manifestDelta.removeSummaries.insert(recordID.recordName)
            }
            AppLog.shared.iCloudSync(
                "Removed \(summaryResolution.loserRecordIDs.count) older summary backup records",
                level: .debug
            )
        }

        let losingRecordIDs = Set(recordIDsToDelete)
        recordsToSave.removeAll { losingRecordIDs.contains($0.recordID) }

        let saveOutcome = try await saveBackupRecords(recordsToSave, validate: validateRemovals)
        let settledRecords = saveOutcome.settledRecords
        try await deleteBackupRecords(recordIDsToDelete)

        if options.includeSettings {
            let settingsResult = try await backupSettingsToiCloud(
                includeSensitiveSettings: options.includeSensitiveSettings
            )
            result.settingsBackedUp = settingsResult.backedUp
            result.includedSensitiveSettings = settingsResult.includedSensitiveSettings
        }

        // MARK: Commit the manifest

        recorder?.begin(.commitManifest)
        // Data operations have all succeeded by here: the manifest never claims a
        // record that failed to upload, and never keeps one that was deleted.
        try validateRemovals()
        let settledManifest = try await applyManifestDelta(manifestDelta)
        try validateRemovals()
        recorder?.endPhase()

        let settledRecordsByID = Dictionary(uniqueKeysWithValues: settledRecords.map { ($0.recordID, $0) })
        for pendingMutation in pendingImportedAudioMutations {
            let recordID = CKRecord.ID(
                recordName: makeBackupRecordName(
                    prefix: Self.backupRecordingRecordPrefix,
                    id: pendingMutation.targetId
                )
            )
            guard let settledRecord = settledRecordsByID[recordID],
                  !hasAudioBackupFields(settledRecord) else { continue }
            try acknowledgePendingCloudMutation(pendingMutation)
        }

        // The settled manifest, not this run's arithmetic on a snapshot that may
        // already be stale: where another device added or removed an entry while
        // this run was in flight, the coordinator rebased onto its record and that
        // is what the cloud now holds. The restore leg reads this snapshot next,
        // and restoring an item another device removed is exactly what it must not
        // do.
        let cloudManifest = settledManifest ?? manifestDelta.applied(to: snapshot.manifest)
        let processedSummary = "processed [recordings: \(result.recordingsBackedUp), " +
            "transcripts: \(result.transcriptsBackedUp), summaries: \(result.summariesBackedUp)]"
        let writeSummary = "saved [records: \(recordsToSave.count)], deleted [records: \(recordIDsToDelete.count)]"
        let cloudSummary = "cloud now [recordings: \(cloudManifest.recordings.count), " +
            "transcripts: \(cloudManifest.transcripts.count), summaries: \(cloudManifest.summaries.count)]"
        AppLog.shared.iCloudSync(
            "Backup write summary - \(processedSummary), \(writeSummary), \(cloudSummary)",
            level: .debug
        )

        // Only a complete run may advance the signature; a partial failure threw
        // long before this line. Audio is the one thing that gets this far
        // unfinished — CloudKit refused the asset, no staging copy could be made
        // of it, or the run reached its staging budget before getting to it. The
        // metadata went either way, and recording the signature
        // here would let every later run take the unchanged-since-last-backup
        // shortcut and never retry the upload.
        if saveOutcome.didDropAudioToSaveMetadata || result.audioFilesPendingRetry > 0 {
            UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
            AppLog.shared.iCloudSync(
                "Audio still needs uploading, so this run is not recorded as a complete backup",
                level: .debug
            )
        } else {
            UserDefaults.standard.set(currentBackupStateSignature, forKey: Self.backupStateSignatureKey)
        }

        // Hand the restore leg what this leg already knows the cloud holds — which
        // is the settled records, not what we set out to write: where another
        // device won a conflict, its copy is the one the restore leg must apply.
        var updatedSnapshot = snapshot
        updatedSnapshot.manifest = cloudManifest
        updatedSnapshot.apply(
            saved: settledRecords + remoteWinnersFoundWhileWriting,
            deleted: recordIDsToDelete
        )
        // Only meaningful when the manifest was trusted to begin with: without that,
        // it never claimed to name everything in the cloud, and pruning against it
        // would throw away the cloud-only records the discovery scan just found.
        if snapshot.manifestWasTrusted {
            updatedSnapshot.dropRecordsTheManifestNoLongerNames()
        }
        return CloudBackupLegOutcome(result: result, snapshot: updatedSnapshot)
    }

    /// Reads the manifest's records plus the deterministic ids of everything held
    /// locally. Two batched requests cover the whole dataset: one for recordings
    /// (without their audio assets) and one for transcripts and summaries.
    private func fetchBackupCloudSnapshot(
        manifest: CloudActiveManifest,
        manifestWasTrusted: Bool,
        recordingRecordNames: Set<String>,
        transcriptRecordNames: Set<String>,
        summaryRecordNames: Set<String>
    ) async throws -> BackupCloudSnapshot {
        var snapshot = BackupCloudSnapshot()
        snapshot.manifest = manifest
        snapshot.manifestWasTrusted = manifestWasTrusted

        let recordingIDs = manifest.recordings.union(recordingRecordNames)
            .sorted()
            .map { CKRecord.ID(recordName: $0) }
        let contentIDs = (manifest.transcripts.union(transcriptRecordNames).sorted() +
            manifest.summaries.union(summaryRecordNames).sorted())
            .map { CKRecord.ID(recordName: $0) }

        if !recordingIDs.isEmpty {
            let outcome = try await cloudExecutor.fetch(
                recordingIDs,
                desiredKeys: Self.recordingMetadataKeys
            )
            recordMetrics(fetch: outcome)
            try outcome.throwIfIncomplete()
            for (recordID, record) in outcome.records
            where record.recordType == Self.backupRecordingRecordType {
                snapshot.recordings[recordID] = record
            }
        }

        if !contentIDs.isEmpty {
            let outcome = try await cloudExecutor.fetch(contentIDs)
            recordMetrics(fetch: outcome)
            try outcome.throwIfIncomplete()
            for (recordID, record) in outcome.records {
                switch record.recordType {
                case Self.backupTranscriptRecordType:
                    snapshot.transcripts[recordID] = record
                case Self.backupSummaryRecordType:
                    snapshot.summaries[recordID] = record
                default:
                    continue
                }
            }
        }

        return snapshot
    }

    /// Refetches the handful of recording records that are about to be written,
    /// this time with every field including the audio asset, so an upload can never
    /// write a partially fetched record back over a complete one.
    private func fullRecordingRecords(
        for recordIDs: [CKRecord.ID]
    ) async throws -> [CKRecord.ID: CKRecord] {
        guard !recordIDs.isEmpty else { return [:] }
        let outcome = try await cloudExecutor.fetch(recordIDs)
        recordMetrics(fetch: outcome)
        try outcome.throwIfIncomplete()
        return outcome.records.filter { $0.value.recordType == Self.backupRecordingRecordType }
    }

    /// Refetches summary records before a relationship-only edit. The deletion
    /// workspace intentionally carries only planner fields, so saving one of its
    /// partial records would overwrite the summary payload with absent fields.
    private func fullSummaryRecords(
        for recordIDs: [CKRecord.ID]
    ) async throws -> [CKRecord.ID: CKRecord] {
        guard !recordIDs.isEmpty else { return [:] }
        let outcome = try await cloudExecutor.fetch(recordIDs)
        recordMetrics(fetch: outcome)
        try outcome.throwIfIncomplete()
        return outcome.records.filter { $0.value.recordType == Self.backupSummaryRecordType }
    }

    /// Combines two record lists by id, keeping the preferred copy where both hold
    /// the same record.
    private static func mergedByRecordID(preferring preferred: [CKRecord], over others: [CKRecord]) -> [CKRecord] {
        var merged: [CKRecord.ID: CKRecord] = [:]
        for record in others {
            merged[record.recordID] = record
        }
        for record in preferred {
            merged[record.recordID] = record
        }
        return Array(merged.values)
    }

    private func mergedRecords(
        _ snapshotRecords: [CKRecord.ID: CKRecord],
        with pendingSaves: [CKRecord],
        ofType recordType: String
    ) -> [CKRecord] {
        var merged = snapshotRecords
        for record in pendingSaves where record.recordType == recordType {
            merged[record.recordID] = record
        }
        return Array(merged.values)
    }

    // MARK: - Record field mapping

    private func applyRecordingFields(
        _ recording: RecordingEntry,
        to record: CKRecord,
        changed: inout Bool
    ) {
        let stableLastModified = recording.lastModified ?? recording.createdAt ?? recording.recordingDate

        updateStringField(Self.fieldRecordingName, value: recording.recordingName, on: record, changed: &changed)
        updateDateField(Self.fieldRecordingDate, value: recording.recordingDate, on: record, changed: &changed)
        updateStringField(Self.fieldRecordingURL, value: recording.recordingURL, on: record, changed: &changed)
        updateDateField(Self.fieldCreatedAt, value: recording.createdAt, on: record, changed: &changed)
        updateDateField(Self.fieldLastModified, value: stableLastModified, on: record, changed: &changed)
        updateInt64Field(Self.fieldFileSize, value: recording.fileSize, on: record, changed: &changed)
        updateDoubleField(Self.fieldDuration, value: recording.duration, on: record, changed: &changed)
        updateStringField(Self.fieldAudioQuality, value: recording.audioQuality, on: record, changed: &changed)
        updateStringField(Self.fieldTranscriptionStatus, value: recording.transcriptionStatus, on: record, changed: &changed)
        updateStringField(Self.fieldSummaryStatus, value: recording.summaryStatus, on: record, changed: &changed)
        updateStringField(Self.fieldTranscriptId, value: recording.transcriptId?.uuidString, on: record, changed: &changed)
        updateStringField(Self.fieldSummaryId, value: recording.summaryId?.uuidString, on: record, changed: &changed)
        updateDoubleField(Self.fieldLocationLatitude, value: recording.locationLatitude, on: record, changed: &changed)
        updateDoubleField(Self.fieldLocationLongitude, value: recording.locationLongitude, on: record, changed: &changed)
        updateDoubleField(Self.fieldLocationAccuracy, value: recording.locationAccuracy, on: record, changed: &changed)
        updateDateField(Self.fieldLocationTimestamp, value: recording.locationTimestamp, on: record, changed: &changed)
        updateStringField(Self.fieldLocationAddress, value: recording.locationAddress, on: record, changed: &changed)
        markBackupRecordActive(record, changed: &changed)
    }

    private func applyTranscriptFields(
        _ transcript: TranscriptEntry,
        to record: CKRecord,
        changed: inout Bool
    ) {
        let stableLastModified = transcript.lastModified ?? transcript.createdAt ?? Date()

        updateStringField(Self.fieldRecordingId, value: transcript.recordingId?.uuidString, on: record, changed: &changed)
        updateStringField(Self.fieldEngine, value: transcript.engine, on: record, changed: &changed)
        updateDateField(Self.fieldCreatedAt, value: transcript.createdAt, on: record, changed: &changed)
        updateDateField(Self.fieldLastModified, value: stableLastModified, on: record, changed: &changed)
        updateDoubleField(Self.fieldProcessingTime, value: transcript.processingTime, on: record, changed: &changed)
        updateDoubleField(Self.fieldConfidence, value: transcript.confidence, on: record, changed: &changed)
        updateStringField(Self.fieldSegments, value: transcript.segments, on: record, changed: &changed)
        updateStringField(Self.fieldSpeakerMappings, value: transcript.speakerMappings, on: record, changed: &changed)
        updateStringField(Self.fieldSelectedRepresentation, value: transcript.selectedRepresentation, on: record, changed: &changed)
        markBackupRecordActive(record, changed: &changed)
    }

    private func applySummaryFields(
        _ summary: SummaryEntry,
        to record: CKRecord,
        changed: inout Bool
    ) {
        let stableGeneratedAt = summary.generatedAt ?? summary.recording?.recordingDate ?? Date()

        updateStringField(Self.fieldRecordingId, value: summary.recordingId?.uuidString, on: record, changed: &changed)
        updateStringField(Self.fieldTranscriptId, value: summary.transcriptId?.uuidString, on: record, changed: &changed)
        updateStringField(Self.fieldSummaryText, value: summary.summary, on: record, changed: &changed)
        updateStringField(Self.fieldTasks, value: summary.tasks, on: record, changed: &changed)
        updateStringField(Self.fieldReminders, value: summary.reminders, on: record, changed: &changed)
        updateStringField(Self.fieldTitles, value: summary.titles, on: record, changed: &changed)
        updateStringField(Self.fieldContentType, value: summary.contentType, on: record, changed: &changed)
        updateStringField(Self.fieldAIMethod, value: summary.aiMethod, on: record, changed: &changed)
        updateDateField(Self.fieldGeneratedAt, value: stableGeneratedAt, on: record, changed: &changed)
        updateIntField(Self.fieldVersion, value: Int(summary.version), on: record, changed: &changed)
        updateIntField(Self.fieldWordCount, value: Int(summary.wordCount), on: record, changed: &changed)
        updateIntField(Self.fieldOriginalLength, value: Int(summary.originalLength), on: record, changed: &changed)
        updateDoubleField(Self.fieldCompressionRatio, value: summary.compressionRatio, on: record, changed: &changed)
        updateDoubleField(Self.fieldConfidence, value: summary.confidence, on: record, changed: &changed)
        updateDoubleField(Self.fieldProcessingTime, value: summary.processingTime, on: record, changed: &changed)
        updateDateField(Self.fieldLastModified, value: stableGeneratedAt, on: record, changed: &changed)
        updateStringField(Self.fieldRecordingName, value: summary.recording?.recordingName, on: record, changed: &changed)
        updateDateField(Self.fieldRecordingDate, value: summary.recording?.recordingDate, on: record, changed: &changed)
        markBackupRecordActive(record, changed: &changed)
    }

    func refreshCloudReviewItems(appCoordinator: AppDataCoordinator) async {
        guard isEnabled else {
            await MainActor.run {
                self.pendingCloudReviewItems = []
                self.cloudReviewError = "Enable iCloud Sync before reviewing cloud items."
            }
            return
        }

        await MainActor.run {
            self.isScanningCloudReviewItems = true
            self.cloudReviewError = nil
        }

        do {
            try await validateiCloudAccountAvailability()
            // A review scan queries the zone, so it queues behind anything already
            // running rather than competing with it for the same records.
            var items: [CloudReviewItem] = []
            // The scan's findings come back through `items`, so this request must
            // keep its own closure rather than riding on another scan's — whether
            // by being coalesced behind one or by joining one already running.
            // A joined request returns with `items` still empty, which would wipe
            // the very list the running scan is building.
            try await operationCoordinator.submit(
                intent: .reviewScan,
                coalescesWithEquivalentRequests: false
            ) { [weak self] in
                guard let self else { return }
                items = try await self.scanCloudOnlyReviewItems(appCoordinator: appCoordinator)
            }
            await MainActor.run {
                self.pendingCloudReviewItems = items
                self.cloudReviewError = nil
                self.isScanningCloudReviewItems = false
            }
        } catch {
            await MainActor.run {
                self.cloudReviewError = error.localizedDescription
                self.isScanningCloudReviewItems = false
            }
        }
    }

    private func ensureActiveManifestMigrationScanIfNeeded(
        appCoordinator: AppDataCoordinator
    ) async throws -> Int {
        guard !activeManifestMigrationCompleted else {
            return pendingCloudReviewItems.count
        }

        let items = try await scanCloudOnlyReviewItems(appCoordinator: appCoordinator)
        await MainActor.run {
            self.pendingCloudReviewItems = items
            self.activeManifestMigrationCompleted = true
            if !items.isEmpty {
                self.lastMaintenanceMessage = "\(items.count) older iCloud item\(items.count == 1 ? "" : "s") held for review."
            }
        }
        return items.count
    }

    private func scanCloudOnlyReviewItems(
        appCoordinator: AppDataCoordinator
    ) async throws -> [CloudReviewItem] {
        var builders: [String: CloudReviewItemBuilder] = [:]
        let trustedManifest = try await fetchTrustedActiveManifestRecordNames()

        let localRecordings = try appCoordinator.coreDataManager.getAllRecordings()
        let localRecordingIds = Set(localRecordings.compactMap { $0.id })
        let localTranscriptIds = Set(try appCoordinator.coreDataManager.getAllTranscripts().compactMap { $0.id })
        let localSummaryIds = Set(try appCoordinator.coreDataManager.getAllSummaries().compactMap { $0.id })
        let locallyExcludedRecordingIds = Set(localRecordings.compactMap { recording in
            recording.isCloudSyncDisabled ? recording.id : nil
        })
        let deletionTargets = try await fetchDeletionTargets()
        let deletedRecordingIds = deletionTargets.recordings

        let recordingRecords = try await fetchBackupRecords(
            recordType: Self.backupRecordingRecordType,
            desiredKeys: Self.recordingMetadataKeys
        )
        let transcriptRecords = try await fetchBackupRecords(recordType: Self.backupTranscriptRecordType)
        let summaryRecords = try await fetchBackupRecords(recordType: Self.backupSummaryRecordType)
        let legacySummaryRecords = try await fetchLegacySummarySyncRecords()
        var legacySchemaBootstrapRecordIDs: [CKRecord.ID] = []

        for record in recordingRecords {
            guard let recordingId = decodeBackupRecordUUID(
                recordName: record.recordID.recordName,
                prefix: Self.backupRecordingRecordPrefix
            ) else {
                continue
            }
            guard !localRecordingIds.contains(recordingId),
                  !locallyExcludedRecordingIds.contains(recordingId),
                  !deletedRecordingIds.contains(recordingId),
                  !trustedManifest.recordings.contains(record.recordID.recordName),
                  !isActiveBackupRecord(record) else {
                continue
            }

            mergeReviewRecord(
                record,
                recordingId: recordingId,
                kind: .recording,
                builders: &builders
            )
        }

        for record in transcriptRecords {
            guard let transcriptId = decodeBackupRecordUUID(
                recordName: record.recordID.recordName,
                prefix: Self.backupTranscriptRecordPrefix
            ) else {
                continue
            }
            let recordingId = (record[Self.fieldRecordingId] as? String).flatMap { UUID(uuidString: $0) }
            guard !localTranscriptIds.contains(transcriptId),
                  !deletionTargets.transcripts.contains(transcriptId),
                  recordingId.map({ !locallyExcludedRecordingIds.contains($0) && !deletedRecordingIds.contains($0) }) ?? true,
                  !trustedManifest.transcripts.contains(record.recordID.recordName),
                  !isActiveBackupRecord(record) else {
                continue
            }

            mergeReviewRecord(
                record,
                recordingId: recordingId,
                kind: .transcript,
                builders: &builders
            )
        }

        for record in summaryRecords {
            guard let summaryId = decodeBackupRecordUUID(
                recordName: record.recordID.recordName,
                prefix: Self.backupSummaryRecordPrefix
            ) else {
                continue
            }
            let recordingId = (record[Self.fieldRecordingId] as? String).flatMap { UUID(uuidString: $0) }
            guard !localSummaryIds.contains(summaryId),
                  !deletionTargets.summaries.contains(summaryId),
                  recordingId.map({ !locallyExcludedRecordingIds.contains($0) && !deletedRecordingIds.contains($0) }) ?? true,
                  !trustedManifest.summaries.contains(record.recordID.recordName),
                  !isActiveBackupRecord(record) else {
                continue
            }

            mergeReviewRecord(
                record,
                recordingId: recordingId,
                kind: .summary,
                builders: &builders
            )
        }

        for record in legacySummaryRecords {
            if isLegacySchemaBootstrapRecord(record) {
                legacySchemaBootstrapRecordIDs.append(record.recordID)
                continue
            }

            let summaryId = UUID(uuidString: record.recordID.recordName)
            let recordingId = (record[CloudKitSummaryRecord.recordingIdField] as? String).flatMap { UUID(uuidString: $0) }
            guard summaryId.map({ !localSummaryIds.contains($0) }) ?? true,
                  summaryId.map({ !deletionTargets.summaries.contains($0) }) ?? true,
                  recordingId.map({ !locallyExcludedRecordingIds.contains($0) && !deletedRecordingIds.contains($0) }) ?? true else {
                continue
            }

            mergeLegacySummaryReviewRecord(record, recordingId: recordingId, builders: &builders)
        }

        let items = builders.values
            .map { $0.makeItem() }
            .sorted {
                ($0.date ?? Date.distantPast) > ($1.date ?? Date.distantPast)
            }

        if !legacySchemaBootstrapRecordIDs.isEmpty {
            do {
                let deletedCount = try await deleteExistingCloudRecords(legacySchemaBootstrapRecordIDs)
                if deletedCount > 0 {
                    AppLog.shared.iCloudSync("Cleaned up \(deletedCount) legacy CloudKit schema bootstrap records")
                }
            } catch {
                AppLog.shared.iCloudSync("Could not clean up legacy schema bootstrap records: \(error.localizedDescription)", level: .error)
            }
        }

        quarantinedBackupRecordNames = Set(items.flatMap { $0.backupRecordNames })
        quarantinedLegacySummaryRecordNames = Set(items.flatMap { $0.legacySummaryRecordNames })
        return items
    }

    private enum CloudReviewRecordKind {
        case recording
        case transcript
        case summary
    }

    private func mergeReviewRecord(
        _ record: CKRecord,
        recordingId: UUID?,
        kind: CloudReviewRecordKind,
        builders: inout [String: CloudReviewItemBuilder]
    ) {
        let key = recordingId?.uuidString ?? record.recordID.recordName
        var builder = builders[key] ?? CloudReviewItemBuilder(recordingId: recordingId)
        builder.recordingId = builder.recordingId ?? recordingId
        builder.backupRecordNames.insert(record.recordID.recordName)
        builder.sourceDeviceIdentifier = builder.sourceDeviceIdentifier ?? (record[Self.fieldDeviceIdentifier] as? String)

        switch kind {
        case .recording:
            builder.hasRecording = true
            // The review scan fetches `recordingMetadataKeys`, which deliberately
            // omits `audioAsset`, so testing that field reported every
            // cloud-only recording as having no audio — right beside the
            // destructive "Delete from iCloud" action. Derive it from the audio
            // metadata that scan actually requests.
            builder.hasAudio = hasAudioBackupFields(record)
            builder.title = builder.title ?? (record[Self.fieldRecordingName] as? String)
            builder.date = builder.date ?? (record[Self.fieldRecordingDate] as? Date)
        case .transcript:
            builder.hasTranscript = true
            builder.date = builder.date ?? (record[Self.fieldCreatedAt] as? Date)
        case .summary:
            builder.hasSummary = true
            builder.title = builder.title ?? (record[Self.fieldRecordingName] as? String)
            builder.date = builder.date ?? (record[Self.fieldGeneratedAt] as? Date) ?? (record[Self.fieldRecordingDate] as? Date)
        }

        builders[key] = builder
    }

    private func mergeLegacySummaryReviewRecord(
        _ record: CKRecord,
        recordingId: UUID?,
        builders: inout [String: CloudReviewItemBuilder]
    ) {
        let key = recordingId?.uuidString ?? record.recordID.recordName
        var builder = builders[key] ?? CloudReviewItemBuilder(recordingId: recordingId)
        builder.recordingId = builder.recordingId ?? recordingId
        builder.legacySummaryRecordNames.insert(record.recordID.recordName)
        builder.hasSummary = true
        builder.title = builder.title ?? (record[CloudKitSummaryRecord.recordingNameField] as? String)
        builder.date = builder.date ?? (record[CloudKitSummaryRecord.generatedAtField] as? Date) ?? (record[CloudKitSummaryRecord.recordingDateField] as? Date)
        builder.sourceDeviceIdentifier = builder.sourceDeviceIdentifier ?? (record[CloudKitSummaryRecord.deviceIdentifierField] as? String)
        builders[key] = builder
    }

    private func isLegacySchemaBootstrapRecord(_ record: CKRecord) -> Bool {
        guard record.recordType == CloudKitSummaryRecord.recordType else {
            return false
        }

        let recordingName = record[CloudKitSummaryRecord.recordingNameField] as? String
        let aiMethod = record[CloudKitSummaryRecord.aiMethodField] as? String
        let summaryText = record[CloudKitSummaryRecord.summaryField] as? String
        let recordingURL = record[CloudKitSummaryRecord.recordingURLField] as? String
        let originalLength = intValue(from: record[CloudKitSummaryRecord.originalLengthField])

        return recordingName == CloudKitSummaryRecord.schemaBootstrapRecordingName &&
            aiMethod == CloudKitSummaryRecord.schemaBootstrapAIMethod &&
            (summaryText?.isEmpty ?? true) &&
            (recordingURL?.isEmpty ?? true) &&
            originalLength == 0
    }

    func restoreCloudReviewItem(
        _ item: CloudReviewItem,
        appCoordinator: AppDataCoordinator,
        includeAudioFiles: Bool
    ) async throws -> CloudRestoreResult {
        guard isEnabled else {
            throw NSError(
                domain: "iCloudStorageManager",
                code: 4006,
                userInfo: [NSLocalizedDescriptionKey: "Enable iCloud Sync before restoring review items."]
            )
        }

        try await validateiCloudAccountAvailability()

        // Restoring one review item still writes records and mutates the manifest,
        // so it takes its turn like any other operation. Running outside the
        // coordinator let it interleave with an erase and put records back after
        // the enumeration had already passed them.
        var result = CloudRestoreResult()
        try await operationCoordinator.submit(
            intent: .restoreToThisDevice,
            allowJoiningRunningOperation: false,
            coalescesWithEquivalentRequests: false
        ) { [weak self] in
            guard let self else { return }
            result = try await self.runReviewItemRestore(
                item,
                appCoordinator: appCoordinator,
                includeAudioFiles: includeAudioFiles
            )
        }
        return result
    }

    private func runReviewItemRestore(
        _ item: CloudReviewItem,
        appCoordinator: AppDataCoordinator,
        includeAudioFiles: Bool
    ) async throws -> CloudRestoreResult {
        let recorder = beginRun(reason: .reviewRestore, intent: .restoreToThisDevice)
        do {
            let result = try await performReviewItemRestore(
                item,
                appCoordinator: appCoordinator,
                includeAudioFiles: includeAudioFiles,
                recorder: recorder
            )
            endRun(recorder, result: .succeeded)
            return result
        } catch {
            // A restore that threw part way through is not a successful one; the
            // metrics have to be able to tell the two apart.
            endRun(recorder, result: .failed)
            throw error
        }
    }

    private func performReviewItemRestore(
        _ item: CloudReviewItem,
        appCoordinator: AppDataCoordinator,
        includeAudioFiles: Bool,
        recorder: CloudSyncRunRecorder?
    ) async throws -> CloudRestoreResult {
        // One batched read covers all three types: the review item names its own
        // records, so there is nothing to search for.
        recorder?.begin(.fetchCloudSnapshot)
        let selectedRecords = try await fetchBackupRecordsByRecordNames(
            item.backupRecordNames,
            expectedRecordTypes: [
                Self.backupRecordingRecordType,
                Self.backupTranscriptRecordType,
                Self.backupSummaryRecordType
            ]
        )
        recorder?.begin(.writeContent)
        var recordsToReactivate: [CKRecord] = []
        for record in selectedRecords {
            var shouldSave = false
            markBackupRecordActive(record, changed: &shouldSave)
            if shouldSave {
                recordsToReactivate.append(record)
            }
        }
        // Another device may have updated one of these between the fetch above and
        // this save. Where it did, the settled copy is the server's, and restoring
        // the one we set out to write would put a stale version on this device.
        let reactivated = try await saveBackupRecords(recordsToReactivate).settledRecords
        let settledByRecordID = Dictionary(
            reactivated.map { ($0.recordID, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let settledRecords = selectedRecords.map { settledByRecordID[$0.recordID] ?? $0 }

        let recordingRecords = settledRecords.filter { $0.recordType == Self.backupRecordingRecordType }
        let transcriptRecords = settledRecords.filter { $0.recordType == Self.backupTranscriptRecordType }
        let summaryRecords = settledRecords.filter { $0.recordType == Self.backupSummaryRecordType }

        removeQuarantineEntries(
            backupRecordNames: item.backupRecordNames,
            legacySummaryRecordNames: item.legacySummaryRecordNames
        )

        recorder?.begin(.commitManifest)
        // Adding the selected records to the manifest, rather than rewriting it,
        // leaves everything another device put there untouched.
        try await applyManifestDelta(
            .adding(
                recordings: Set(recordingRecords.map { $0.recordID.recordName }),
                transcripts: Set(transcriptRecords.map { $0.recordID.recordName }),
                summaries: Set(summaryRecords.map { $0.recordID.recordName })
            )
        )

        // Restore only what the user selected. The old flow followed a single-item
        // restore with a full restore, a full backup, and a second full review
        // scan — four passes over the whole dataset to bring back one item.
        recorder?.begin(.applyCloudWinners)
        var result = CloudRestoreResult()
        if !selectedRecords.isEmpty {
            result = try await restoreSelectedBackupRecords(
                recordingRecords: recordingRecords,
                transcriptRecords: transcriptRecords,
                summaryRecords: summaryRecords,
                appCoordinator: appCoordinator,
                includeAudioFiles: includeAudioFiles
            )
        }

        let legacyRestored = try await restoreSelectedLegacySummaryRecords(
            recordNames: item.legacySummaryRecordNames,
            appCoordinator: appCoordinator
        )
        result.summariesRestored += legacyRestored
        recorder?.endPhase()

        await MainActor.run {
            self.pendingCloudReviewItems.removeAll { $0.id == item.id }
            self.lastMaintenanceMessage = "Restored \(item.title) from iCloud review."
        }
        return result
    }

    /// Restores exactly the records the user picked out of the review list, by
    /// running the ordinary restore leg against a snapshot containing only those
    /// records. Nothing else on the device or in the cloud is touched.
    private func restoreSelectedBackupRecords(
        recordingRecords: [CKRecord],
        transcriptRecords: [CKRecord],
        summaryRecords: [CKRecord],
        appCoordinator: AppDataCoordinator,
        includeAudioFiles: Bool
    ) async throws -> CloudRestoreResult {
        var snapshot = BackupCloudSnapshot()
        for record in recordingRecords {
            snapshot.recordings[record.recordID] = record
        }
        for record in transcriptRecords {
            snapshot.transcripts[record.recordID] = record
        }
        for record in summaryRecords {
            snapshot.summaries[record.recordID] = record
        }

        return try await performRestore(
            appCoordinator: appCoordinator,
            includeAudioFiles: includeAudioFiles,
            restoreSettings: false,
            preflight: CloudSyncPreflight(deletionTargets: try await fetchDeletionTargets()),
            snapshot: snapshot,
            recorder: nil,
            reportsEmptyCloudAsError: false
        )
    }

    func deleteCloudReviewItem(_ item: CloudReviewItem) async throws -> Int {
        guard isEnabled else {
            throw NSError(
                domain: "iCloudStorageManager",
                code: 4007,
                userInfo: [NSLocalizedDescriptionKey: "Enable iCloud Sync before deleting review items."]
            )
        }

        try await validateiCloudAccountAvailability()

        // Deleting a review item removes cloud records and rewrites the manifest,
        // so it queues with everything else rather than racing it.
        var deletedCount = 0
        try await operationCoordinator.submit(
            intent: .deletionFlush,
            allowJoiningRunningOperation: false,
            coalescesWithEquivalentRequests: false
        ) { [weak self] in
            guard let self else { return }
            deletedCount = try await self.performReviewItemDeletion(item)
        }
        return deletedCount
    }

    private func performReviewItemDeletion(_ item: CloudReviewItem) async throws -> Int {
        var recordIDs = item.backupRecordNames.map { CKRecord.ID(recordName: $0) }
        recordIDs.append(contentsOf: item.legacySummaryRecordNames.map { CKRecord.ID(recordName: $0) })

        let deletedCount = try await deleteExistingCloudRecords(recordIDs)
        try await removeBackupRecordNamesFromContentIndex(
            recordingRecordNames: item.backupRecordNames.filter { $0.hasPrefix(Self.backupRecordingRecordPrefix) },
            transcriptRecordNames: item.backupRecordNames.filter { $0.hasPrefix(Self.backupTranscriptRecordPrefix) },
            summaryRecordNames: item.backupRecordNames.filter { $0.hasPrefix(Self.backupSummaryRecordPrefix) })

        removeQuarantineEntries(
            backupRecordNames: item.backupRecordNames,
            legacySummaryRecordNames: item.legacySummaryRecordNames
        )
        await MainActor.run {
            self.pendingCloudReviewItems.removeAll { $0.id == item.id }
            self.lastMaintenanceMessage = "Deleted \(item.title) from iCloud review records."
        }
        return deletedCount
    }

    func restoreAllDataFromiCloud(
        appCoordinator: AppDataCoordinator,
        includeAudioFiles: Bool,
        restoreSettings: Bool
    ) async throws -> CloudRestoreResult {
        guard isEnabled else {
            throw NSError(
                domain: "iCloudStorageManager",
                code: 4002,
                userInfo: [NSLocalizedDescriptionKey: "Enable iCloud Sync before restoring."]
            )
        }
        var result = CloudRestoreResult()
        isUserTransferWaitingForRunningSync = operationCoordinator.isRunning
        defer { isUserTransferWaitingForRunningSync = false }
        try await operationCoordinator.submit(
            intent: .restoreToThisDevice,
            allowJoiningRunningOperation: false,
            coalescesWithEquivalentRequests: false
        ) { [weak self] in
            guard let self else { return }
            self.isUserTransferWaitingForRunningSync = false
            result = try await self.performManualRestore(
                appCoordinator: appCoordinator,
                includeAudioFiles: includeAudioFiles,
                restoreSettings: restoreSettings
            )
        }
        return result
    }

    private func performManualRestore(
        appCoordinator: AppDataCoordinator,
        includeAudioFiles: Bool,
        restoreSettings: Bool
    ) async throws -> CloudRestoreResult {
        isManualCloudTransferInProgress = true
        defer { isManualCloudTransferInProgress = false }

        let recorder = beginRun(reason: .manualRestore, intent: .restoreToThisDevice)
        do {
            try await validateiCloudAccountAvailability()
            await MainActor.run {
                self.syncStatus = .syncing
                self.lastError = nil
            }

            let preflight = try await performDeletionPreflight(
                appCoordinator: appCoordinator,
                recorder: recorder
            )
            let result = try await performRestore(
                appCoordinator: appCoordinator,
                includeAudioFiles: includeAudioFiles,
                restoreSettings: restoreSettings,
                preflight: preflight,
                snapshot: nil,
                recorder: recorder
            )

            await MainActor.run {
                self.lastSyncDate = Date()
                UserDefaults.standard.set(self.lastSyncDate, forKey: "lastSyncDate")
                self.syncStatus = .completed
                self.lastError = nil
            }
            endRun(recorder, result: .succeeded)
            return result
        } catch {
            endRun(recorder, result: .failed)
            await MainActor.run {
                self.syncStatus = .failed(error.localizedDescription)
                self.lastError = error.localizedDescription
            }
            throw error
        }
    }

    /// The restore leg proper.
    ///
    /// `snapshot` is the backup leg's view of the cloud when the two run together;
    /// only a standalone restore reads the records itself.
    /// - Parameter reportsEmptyCloudAsError: only a restore the user asked for
    ///   should fail when the cloud turns out to be empty. During a routine
    ///   reconcile an empty cloud is an ordinary state — a new account, or a device
    ///   whose recordings are all marked Keep on This Device — and raising an error
    ///   there would fail every sync and stop the throttle clock from ever advancing.
    func performRestore(
        appCoordinator: AppDataCoordinator,
        includeAudioFiles: Bool,
        restoreSettings: Bool,
        preflight: CloudSyncPreflight,
        snapshot: BackupCloudSnapshot?,
        recorder: CloudSyncRunRecorder?,
        reportsEmptyCloudAsError: Bool = true
    ) async throws -> CloudRestoreResult {
        do {
            var result = CloudRestoreResult()
            let context = appCoordinator.coreDataManager.managedObjectContext
            #if DEBUG
            let fileManager = restoredAudioFileManagerForTesting ?? FileManager.default
            #else
            let fileManager = FileManager.default
            #endif
            var deletionTargets = try deletionTargetsIncludingPendingMutations(preflight.deletionTargets)

            let restoreSnapshot: BackupCloudSnapshot
            if let snapshot {
                // Shared with the backup leg: it has just read the cloud and made
                // it agree with this device, so reading the same records again
                // would be pure duplication.
                restoreSnapshot = snapshot
            } else {
                recorder?.begin(.fetchCloudSnapshot)
                let manifestState = try await contentIndexCoordinator.fetchManifestState()
                restoreSnapshot = try await fetchBackupCloudSnapshot(
                    manifest: manifestState.manifest,
                    manifestWasTrusted: manifestState.isTrusted,
                    recordingRecordNames: [],
                    transcriptRecordNames: [],
                    summaryRecordNames: []
                )
            }

            var recordingRecords = Array(restoreSnapshot.recordings.values)
            var transcriptRecords = Array(restoreSnapshot.transcripts.values)
            var summaryRecords = Array(restoreSnapshot.summaries.values)
            let importedAudioRemovalFailures = preflight.markerApplication.importedAudioRemovalsFailed

            // Without a trusted manifest the snapshot holds only the ids this device
            // already knew to ask for. Deciding on emptiness alone meant a device
            // with any local data of its own quietly stopped discovering
            // cloud-only records — a first install found them, an established
            // device never did.
            //
            // The state that matters is the one from *before* this run wrote
            // anything. Re-reading it here trusted a manifest the backup leg had
            // just created from locally known ids alone, which skipped the scan and
            // left active cloud-only records undiscoverable: they are absent from
            // the new manifest, and the review scan deliberately ignores active
            // records, so nothing would ever look for them again.
            if !restoreSnapshot.manifestWasTrusted ||
                (recordingRecords.isEmpty && transcriptRecords.isEmpty && summaryRecords.isEmpty) {
                // A first install, a restored device, an untrusted manifest, or a
                // repair — the situations where a full scan is the right tool.
                recorder?.begin(.fetchCloudSnapshot)
                let scannedRecordings = try await fetchBackupRecords(
                    recordType: Self.backupRecordingRecordType,
                    desiredKeys: Self.recordingMetadataKeys
                )
                let scannedTranscripts = try await fetchBackupRecords(
                    recordType: Self.backupTranscriptRecordType)
                let scannedSummaries = try await fetchBackupRecords(
                    recordType: Self.backupSummaryRecordType)

                // Merged, not replaced: the snapshot carries what this run just
                // settled — including a record another device won a conflict with,
                // which a scan started from the server's stored copy would not show.
                recordingRecords = Self.mergedByRecordID(preferring: recordingRecords, over: scannedRecordings)
                transcriptRecords = Self.mergedByRecordID(preferring: transcriptRecords, over: scannedTranscripts)
                summaryRecords = Self.mergedByRecordID(preferring: summaryRecords, over: scannedSummaries)

                if !recordingRecords.isEmpty || !transcriptRecords.isEmpty || !summaryRecords.isEmpty {
                    AppLog.shared.iCloudSync(
                        "Restore bootstrap scan - recordings: \(recordingRecords.count), " +
                        "transcripts: \(transcriptRecords.count), summaries: \(summaryRecords.count)",
                        level: .debug
                    )
                }
            }

            let hadContentBackupRecords =
                !recordingRecords.isEmpty || !transcriptRecords.isEmpty || !summaryRecords.isEmpty

            // An imported-audio tombstone is field-level deletion intent. Remove
            // every audio-bearing field before the asset refetch below so a device
            // that still has the placeholder cannot download or upload it again.
            recordingRecords = removingImportedAudio(from: recordingRecords, targets: deletionTargets)

            if includeAudioFiles {
                // The snapshot skipped audio assets. Bring them down only for the
                // recordings whose audio is not already on this device.
                let localAudioByteCounts = try localAudioByteCountsByRecordingId(
                    appCoordinator: appCoordinator,
                    fileManager: fileManager
                )
                recordingRecords = try await recordingRecordsWithAudioAssets(
                    recordingRecords,
                    localAudioByteCounts: localAudioByteCounts
                )
            }

            let trustedActiveManifest = try await fetchTrustedActiveManifestRecordNames()
            var restoredSettings = false
            var restoredSensitiveSettings = false
            if restoreSettings {
                let settingsResult = try await restoreSettingsFromiCloud()
                restoredSettings = settingsResult.restored
                restoredSensitiveSettings = settingsResult.includedSensitiveSettings
            }

            // Local deletions can commit during any of the reads above. From this
            // read through the content save below there must be no suspension when
            // applying content: the outbox and the local rows are one actor-owned
            // decision. In particular, a missing row is not permission to revive it.
            deletionTargets = try deletionTargetsIncludingPendingMutations(deletionTargets)
            recordingRecords = removingImportedAudio(from: recordingRecords, targets: deletionTargets)

            recorder?.begin(.applyCloudWinners)
            let locallyExcludedRecordingIds = Set(try appCoordinator.coreDataManager.getAllRecordings().compactMap { recording in
                recording.isCloudSyncDisabled ? recording.id : nil
            })
            if !locallyExcludedRecordingIds.isEmpty {
                recordingRecords = recordingRecords.filter { record in
                    guard let recordingId = decodeBackupRecordUUID(
                        recordName: record.recordID.recordName,
                        prefix: Self.backupRecordingRecordPrefix
                    ) else {
                        return true
                    }
                    return !locallyExcludedRecordingIds.contains(recordingId)
                }
                transcriptRecords = transcriptRecords.filter {
                    !backupRecordBelongsToExcludedRecording($0, excludedRecordingIds: locallyExcludedRecordingIds)
                }
                summaryRecords = summaryRecords.filter {
                    !backupRecordBelongsToExcludedRecording($0, excludedRecordingIds: locallyExcludedRecordingIds)
                }
            }

            recordingRecords = recordingRecords.filter { record in
                guard let recordingId = decodeBackupRecordUUID(
                    recordName: record.recordID.recordName,
                    prefix: Self.backupRecordingRecordPrefix
                ) else {
                    return false
                }
                return !deletionTargets.recordings.contains(recordingId)
            }
            transcriptRecords = transcriptRecords.filter { record in
                guard let transcriptId = decodeBackupRecordUUID(
                    recordName: record.recordID.recordName,
                    prefix: Self.backupTranscriptRecordPrefix
                ) else {
                    return false
                }
                guard !deletionTargets.transcripts.contains(transcriptId) else {
                    return false
                }
                guard let recordingId = (record[Self.fieldRecordingId] as? String).flatMap({ UUID(uuidString: $0) }) else {
                    return true
                }
                return !deletionTargets.recordings.contains(recordingId)
            }
            summaryRecords = summaryRecords.filter { record in
                guard let summaryId = decodeBackupRecordUUID(
                    recordName: record.recordID.recordName,
                    prefix: Self.backupSummaryRecordPrefix
                ) else {
                    return false
                }
                guard !deletionTargets.summaries.contains(summaryId) else {
                    return false
                }
                guard let recordingId = (record[Self.fieldRecordingId] as? String).flatMap({ UUID(uuidString: $0) }) else {
                    return true
                }
                return !deletionTargets.recordings.contains(recordingId)
            }

            // A child tombstone must also win over stale relationship fields on a
            // parent record captured before the cloud-side cleanup completed. Keep
            // the surviving parent/summary, but never restore a deleted child link.
            recordingRecords = recordingRecords.map { record in
                if let transcriptId = (record[Self.fieldTranscriptId] as? String)
                    .flatMap(UUID.init(uuidString:)),
                   deletionTargets.transcripts.contains(transcriptId) {
                    record[Self.fieldTranscriptId] = nil
                    record[Self.fieldTranscriptionStatus] = ProcessingStatus.notStarted.rawValue
                }
                if let summaryId = (record[Self.fieldSummaryId] as? String)
                    .flatMap(UUID.init(uuidString:)),
                   deletionTargets.summaries.contains(summaryId) {
                    record[Self.fieldSummaryId] = nil
                    record[Self.fieldSummaryStatus] = ProcessingStatus.notStarted.rawValue
                }
                return record
            }
            summaryRecords = summaryRecords.map { record in
                if let transcriptId = (record[Self.fieldTranscriptId] as? String)
                    .flatMap(UUID.init(uuidString:)),
                   deletionTargets.transcripts.contains(transcriptId) {
                    record[Self.fieldTranscriptId] = nil
                }
                return record
            }

            let deletedRecordingIds = deletionTargets.recordings
            var backupRecordNamesHeldForReview = quarantinedBackupRecordNames
            var heldReviewKeys = Set<String>()
            var heldRecordingIds = Set<UUID>()

            func holdBackupRecordForReview(_ record: CKRecord, recordingId: UUID?) {
                backupRecordNamesHeldForReview.insert(record.recordID.recordName)
                let reviewKey = recordingId?.uuidString ?? record.recordID.recordName
                heldReviewKeys.insert(reviewKey)
                if let recordingId {
                    heldRecordingIds.insert(recordingId)
                }
            }

            func shouldRestoreCloudOnlyRecord(
                _ record: CKRecord,
                trustedRecordNames: Set<String>
            ) -> Bool {
                if backupRecordNamesHeldForReview.contains(record.recordID.recordName) {
                    return false
                }
                return trustedRecordNames.contains(record.recordID.recordName) || isActiveBackupRecord(record)
            }

            AppLog.shared.iCloudSync(
                "Backup restore candidates - recordings: \(recordingRecords.count), " +
                "transcripts: \(transcriptRecords.count), summaries: \(summaryRecords.count)",
                level: .debug
            )

            // Resolve duplicate transcript/summary records for the same recording by timestamp.
            let transcriptResolution = resolveLatestRecordsPerRecording(
                transcriptRecords,
                recordingIdField: Self.fieldRecordingId,
                timestampKeys: [Self.fieldLastModified, Self.fieldCreatedAt]
            )
            if transcriptResolution.keptRecords.count != transcriptRecords.count {
                AppLog.shared.iCloudSync(
                    "Restore selected newest transcript per recording; " +
                    "ignored \(transcriptRecords.count - transcriptResolution.keptRecords.count) older records",
                    level: .debug
                )
            }
            transcriptRecords = transcriptResolution.keptRecords

            let summaryResolution = resolveLatestRecordsPerRecording(
                summaryRecords,
                recordingIdField: Self.fieldRecordingId,
                timestampKeys: [Self.fieldLastModified, Self.fieldGeneratedAt, Self.fieldCreatedAt]
            )
            if summaryResolution.keptRecords.count != summaryRecords.count {
                AppLog.shared.iCloudSync(
                    "Restore selected newest summary per recording; " +
                    "ignored \(summaryRecords.count - summaryResolution.keptRecords.count) older records",
                    level: .debug
                )
            }
            summaryRecords = summaryResolution.keptRecords

            var recordingsById = [UUID: RecordingEntry]()
            for recording in try appCoordinator.coreDataManager.getAllRecordings() {
                if let id = recording.id {
                    recordingsById[id] = recording
                }
            }

            // What this run will actually materialize content for. Counting every
            // record in the snapshot was wrong: a child the loops below reject —
            // quarantined, inactive, or with an undecodable name — would still mark
            // its parent as having content, so an audio-less parent got created with
            // nothing attached and the next launch's orphan cleanup deleted it
            // again. That is the very churn `cloudRecordingHasNothingToRestore`
            // exists to stop, so the eligibility test has to match the child loops'.
            func recordingIdsWithRestorableChildren(
                _ records: [CKRecord],
                prefix: String,
                trustedRecordNames: Set<String>,
                locallyPresentIds: Set<UUID>
            ) -> Set<UUID> {
                Set(
                    records.compactMap { record -> UUID? in
                        guard let childId = decodeBackupRecordUUID(
                            recordName: record.recordID.recordName,
                            prefix: prefix
                        ),
                            let recordingId = (record[Self.fieldRecordingId] as? String)
                                .flatMap(UUID.init(uuidString:))
                        else {
                            return nil
                        }
                        // An existing local row restores unconditionally; only a
                        // cloud-only child has to earn its place.
                        guard locallyPresentIds.contains(childId)
                                || shouldRestoreCloudOnlyRecord(
                                    record,
                                    trustedRecordNames: trustedRecordNames
                                )
                        else {
                            return nil
                        }
                        return recordingId
                    }
                )
            }

            let coreDataManager = appCoordinator.coreDataManager
            let transcriptRecordingIds = recordingIdsWithRestorableChildren(
                transcriptRecords,
                prefix: Self.backupTranscriptRecordPrefix,
                trustedRecordNames: trustedActiveManifest.transcripts,
                locallyPresentIds: try coreDataManager.existingTranscriptIDs(
                    in: Set(transcriptRecords.compactMap {
                        decodeBackupRecordUUID(
                            recordName: $0.recordID.recordName,
                            prefix: Self.backupTranscriptRecordPrefix
                        )
                    })
                )
            )
            let summaryRecordingIds = recordingIdsWithRestorableChildren(
                summaryRecords,
                prefix: Self.backupSummaryRecordPrefix,
                trustedRecordNames: trustedActiveManifest.summaries,
                locallyPresentIds: try coreDataManager.existingSummaryIDs(
                    in: Set(summaryRecords.compactMap {
                        decodeBackupRecordUUID(
                            recordName: $0.recordID.recordName,
                            prefix: Self.backupSummaryRecordPrefix
                        )
                    })
                )
            )
            var contentlessRecordingsSkipped = 0

            for record in recordingRecords {
                guard let recordingId = decodeBackupRecordUUID(
                    recordName: record.recordID.recordName,
                    prefix: Self.backupRecordingRecordPrefix
                ) else {
                    continue
                }
                let existing = recordingsById[recordingId]
                if existing == nil {
                    if deletedRecordingIds.contains(recordingId) ||
                        !shouldRestoreCloudOnlyRecord(record, trustedRecordNames: trustedActiveManifest.recordings) {
                        holdBackupRecordForReview(record, recordingId: recordingId)
                        continue
                    }
                    // Creating this row would only hand the next launch's orphan
                    // cleanup something to delete again. Leave the cloud record alone.
                    if Self.cloudRecordingHasNothingToRestore(
                        record,
                        recordingId: recordingId,
                        transcriptRecordingIds: transcriptRecordingIds,
                        summaryRecordingIds: summaryRecordingIds
                    ) {
                        contentlessRecordingsSkipped += 1
                        continue
                    }
                }
                let entry = existing ?? RecordingEntry(context: context)

                if existing == nil {
                    entry.id = recordingId
                    result.recordingsRestored += 1
                }

                let applyCloudRecording = existing.map { local in
                    Self.shouldApplyCloudVersion(
                        cloudTimestamp: backupRecordContentTimestamp(
                            record,
                            keys: Self.recordingContentTimestampKeys
                        ),
                        localTimestamp: localRecordingContentTimestamp(local)
                    )
                } ?? true

                if applyCloudRecording {
                    entry.assignIfChanged(\.recordingName, record[Self.fieldRecordingName] as? String)
                    entry.assignIfChanged(\.recordingDate, record[Self.fieldRecordingDate] as? Date)
                    entry.assignIfChanged(\.createdAt, record[Self.fieldCreatedAt] as? Date)
                    entry.assignIfChanged(\.lastModified, record[Self.fieldLastModified] as? Date)
                    entry.assignIfChanged(\.fileSize, int64Value(from: record[Self.fieldFileSize]))
                    entry.assignIfChanged(\.duration, doubleValue(from: record[Self.fieldDuration]))
                    entry.assignIfChanged(\.audioQuality, record[Self.fieldAudioQuality] as? String)
                    // A record that states no status says nothing about it. Writing
                    // nil here cleared the status the relink below repairs to
                    // "completed" for a linked transcript, so the two rewrote the
                    // row against each other on every restore of an unchanged record.
                    if let transcriptionStatus = record[Self.fieldTranscriptionStatus] as? String {
                        entry.assignIfChanged(\.transcriptionStatus, transcriptionStatus)
                    }
                    if let summaryStatus = record[Self.fieldSummaryStatus] as? String {
                        entry.assignIfChanged(\.summaryStatus, summaryStatus)
                    }
                    entry.assignIfChanged(\.transcriptId, (record[Self.fieldTranscriptId] as? String).flatMap { UUID(uuidString: $0) })
                    entry.assignIfChanged(\.summaryId, (record[Self.fieldSummaryId] as? String).flatMap { UUID(uuidString: $0) })
                    entry.assignIfChanged(\.locationLatitude, doubleValue(from: record[Self.fieldLocationLatitude]))
                    entry.assignIfChanged(\.locationLongitude, doubleValue(from: record[Self.fieldLocationLongitude]))
                    entry.assignIfChanged(\.locationAccuracy, doubleValue(from: record[Self.fieldLocationAccuracy]))
                    entry.assignIfChanged(\.locationTimestamp, record[Self.fieldLocationTimestamp] as? Date)
                    entry.assignIfChanged(\.locationAddress, record[Self.fieldLocationAddress] as? String)
                } else {
                    // This device has the newer edit; the backup leg already declined to
                    // overwrite the cloud copy, so leave the local row untouched.
                    result.localItemsKeptAsNewer += 1
                }

                // Same rule as the asset fetch above. A record the backup leg has
                // just saved still carries this device's own staged upload, and a
                // tie counts as the cloud winning, so without it every pass copied
                // audio this device already holds back over itself.
                if applyCloudRecording,
                   includeAudioFiles,
                   let asset = record[Self.fieldAudioAsset] as? CKAsset,
                   let assetURL = asset.fileURL,
                   fileManager.fileExists(atPath: assetURL.path),
                   Self.cloudAudioNeedsDownload(
                       localAudioByteCount: existing.flatMap {
                           localAudioByteCount(for: $0, appCoordinator: appCoordinator, fileManager: fileManager)
                       },
                       cloudAudioByteCount: Self.cloudAudioByteCount(record)
                   ) {
                    let backupFileName = (record[Self.fieldAudioFileName] as? String) ?? "\(recordingId.uuidString).m4a"
                    // Use recording ID as the filename to avoid collisions when
                    // multiple recordings share the same original basename.
                    let fileExtension = (backupFileName as NSString).pathExtension.isEmpty ? "m4a" : (backupFileName as NSString).pathExtension
                    let uniqueFileName = "\(recordingId.uuidString).\(fileExtension)"
                    let destinationURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent(uniqueFileName)

                    // One unreadable asset must not take the rest of the restore
                    // with it. CloudKit's asset cache is a `Caches` directory the
                    // system may purge, and the maintenance sweep can reach a file
                    // this loop has not copied yet, so the copy is genuinely
                    // fallible. Stage before replacing so failure preserves any
                    // existing local audio and its URL while metadata can restore.
                    do {
                        try RestoredAudioFileInstaller.install(
                            from: assetURL, to: destinationURL, fileManager: fileManager
                        )
                        entry.recordingURL = appCoordinator.coreDataManager.urlToRelativePath(destinationURL) ?? uniqueFileName
                        // The audio is local now, so the row stands on its own.
                        entry.hasCloudAudio = false
                        result.audioFilesRestored += 1
                    } catch {
                        result.audioFilesFailedToRestore += 1
                        AppLog.shared.iCloudSync(
                            "Could not copy restored audio out of the CloudKit cache: \(error.localizedDescription)",
                            level: .error
                        )
                    }
                } else if existing == nil {
                    // Keep metadata-only records when audio backup is disabled or unavailable.
                    entry.recordingURL = nil
                    // Mark *why* the URL is absent. Without this the row is
                    // indistinguishable from an abandoned local orphan, so
                    // `cleanupOrphanedRecordings` deleted it on the next launch and
                    // restore recreated it on the one after — forever, and with the
                    // backup signature changing each time so the sync throttle never
                    // closed. The audio exists; this device simply has not fetched it.
                    entry.hasCloudAudio = Self.cloudRecordingNamesAudio(record)
                } else if applyCloudRecording,
                          deletionTargets.importedAudioRecordings.contains(recordingId),
                          !importedAudioRemovalFailures.contains(recordingId),
                          record[Self.fieldRecordingURL] == nil,
                          !hasAudioBackupFields(record) {
                    // The cloud copy won and says this recording has no audio at all.
                    // `recordingURL` used to be the one field the restore leg could
                    // write but never clear, so a deliberate audio removal could
                    // reach CloudKit and still never reach this device: the row kept
                    // its stale URL, re-uploaded it on the next tie, and resurrected
                    // the placeholder on the device that deleted it.
                    //
                    // The explicit marker is required: a metadata-only cloud
                    // record is not by itself proof that this device's healthy
                    // local audio was deleted. The failure guard also keeps a
                    // failed local file removal eligible for retry.
                    entry.recordingURL = nil
                }

                recordingsById[recordingId] = entry
            }

            if contentlessRecordingsSkipped > 0 {
                AppLog.shared.iCloudSync(
                    "Restore skipped \(contentlessRecordingsSkipped) cloud recording(s) with no audio, "
                        + "transcript or summary; local orphan cleanup would delete them again",
                    level: .debug
                )
            }

            var transcriptsById = [UUID: TranscriptEntry]()
            for transcript in try appCoordinator.coreDataManager.getAllTranscripts() {
                if let id = transcript.id {
                    transcriptsById[id] = transcript
                }
            }

            for record in transcriptRecords {
                guard let transcriptId = decodeBackupRecordUUID(
                    recordName: record.recordID.recordName,
                    prefix: Self.backupTranscriptRecordPrefix
                ) else {
                    continue
                }
                let existing = transcriptsById[transcriptId]
                let recordingId = (record[Self.fieldRecordingId] as? String).flatMap { UUID(uuidString: $0) }
                if existing == nil {
                    if recordingId.map({ deletedRecordingIds.contains($0) || heldRecordingIds.contains($0) }) == true ||
                        !shouldRestoreCloudOnlyRecord(record, trustedRecordNames: trustedActiveManifest.transcripts) {
                        holdBackupRecordForReview(record, recordingId: recordingId)
                        continue
                    }
                }
                let entry = existing ?? TranscriptEntry(context: context)

                if existing == nil {
                    entry.id = transcriptId
                    result.transcriptsRestored += 1
                }

                let applyCloudTranscript = existing.map { local in
                    Self.shouldApplyCloudVersion(
                        cloudTimestamp: backupRecordContentTimestamp(
                            record,
                            keys: Self.transcriptContentTimestampKeys
                        ),
                        localTimestamp: localTranscriptContentTimestamp(local)
                    )
                } ?? true

                if applyCloudTranscript {
                    entry.assignIfChanged(\.recordingId, recordingId)
                    entry.assignIfChanged(\.engine, record[Self.fieldEngine] as? String)
                    entry.assignIfChanged(\.createdAt, record[Self.fieldCreatedAt] as? Date)
                    entry.assignIfChanged(\.lastModified, record[Self.fieldLastModified] as? Date)
                    entry.assignIfChanged(\.processingTime, doubleValue(from: record[Self.fieldProcessingTime]))
                    entry.assignIfChanged(\.confidence, doubleValue(from: record[Self.fieldConfidence]))
                    entry.assignIfChanged(\.segments, record[Self.fieldSegments] as? String)
                    entry.assignIfChanged(\.speakerMappings, record[Self.fieldSpeakerMappings] as? String)
                    // A record written before this field existed says nothing
                    // about the user's choice; keep the local one.
                    if let selectedRepresentation = record[Self.fieldSelectedRepresentation] as? String {
                        entry.assignIfChanged(\.selectedRepresentation, selectedRepresentation)
                    }
                } else {
                    result.localItemsKeptAsNewer += 1
                }

                if let recordingId, let recording = recordingsById[recordingId] {
                    entry.assignIfChanged(\.recording, recording)

                    // `existing` is matched on transcript id, so a cloud row with a
                    // *different* id — the other device deleted and retranscribed —
                    // arrives with nothing to compare against and would relink the
                    // recording to the older transcript. Arbitrate against whatever
                    // the recording currently points at before repointing it.
                    if Self.shouldRelinkRestoredRow(
                        candidateId: transcriptId,
                        candidateTimestamp: localTranscriptContentTimestamp(entry),
                        linkedId: recording.transcriptId ?? recording.transcript?.id,
                        linkedTimestamp: recording.transcript.map(localTranscriptContentTimestamp) ?? nil
                    ) {
                        recording.assignIfChanged(\.transcript, entry)
                        recording.assignIfChanged(\.transcriptId, transcriptId)
                        if recording.transcriptionStatus == nil || recording.transcriptionStatus?.isEmpty == true {
                            recording.assignIfChanged(\.transcriptionStatus, ProcessingStatus.completed.rawValue)
                        }
                    } else {
                        result.localItemsKeptAsNewer += 1
                    }
                }

                transcriptsById[transcriptId] = entry
            }

            var summariesById = [UUID: SummaryEntry]()
            for summary in try appCoordinator.coreDataManager.getAllSummaries() {
                if let id = summary.id {
                    summariesById[id] = summary
                }
            }

            for record in summaryRecords {
                guard let summaryId = decodeBackupRecordUUID(
                    recordName: record.recordID.recordName,
                    prefix: Self.backupSummaryRecordPrefix
                ) else {
                    continue
                }
                let existing = summariesById[summaryId]
                let recordingId = (record[Self.fieldRecordingId] as? String).flatMap { UUID(uuidString: $0) }
                if existing == nil {
                    if recordingId.map({ deletedRecordingIds.contains($0) || heldRecordingIds.contains($0) }) == true ||
                        !shouldRestoreCloudOnlyRecord(record, trustedRecordNames: trustedActiveManifest.summaries) {
                        holdBackupRecordForReview(record, recordingId: recordingId)
                        continue
                    }
                }
                let entry = existing ?? SummaryEntry(context: context)

                if existing == nil {
                    entry.id = summaryId
                    result.summariesRestored += 1
                }

                let transcriptId = (record[Self.fieldTranscriptId] as? String).flatMap { UUID(uuidString: $0) }

                let applyCloudSummary = existing.map { local in
                    Self.shouldApplyCloudVersion(
                        cloudTimestamp: backupRecordContentTimestamp(
                            record,
                            keys: Self.summaryContentTimestampKeys
                        ),
                        localTimestamp: localSummaryContentTimestamp(local)
                    )
                } ?? true

                if applyCloudSummary {
                    entry.assignIfChanged(\.recordingId, recordingId)
                    entry.assignIfChanged(\.transcriptId, transcriptId)
                    entry.assignIfChanged(\.summary, record[Self.fieldSummaryText] as? String)
                    entry.assignIfChanged(\.tasks, record[Self.fieldTasks] as? String)
                    entry.assignIfChanged(\.reminders, record[Self.fieldReminders] as? String)
                    entry.assignIfChanged(\.titles, record[Self.fieldTitles] as? String)
                    entry.assignIfChanged(\.contentType, record[Self.fieldContentType] as? String)
                    entry.assignIfChanged(\.aiMethod, record[Self.fieldAIMethod] as? String)
                    entry.assignIfChanged(
                        \.generatedAt,
                        Self.restoredSummaryTimestamp(
                            cloudContentTimestamp: backupRecordContentTimestamp(
                                record,
                                keys: Self.summaryContentTimestampKeys
                            ),
                            cloudGeneratedAt: record[Self.fieldGeneratedAt] as? Date
                        )
                    )
                    entry.assignIfChanged(\.version, Int32(intValue(from: record[Self.fieldVersion], defaultValue: 1)))
                    entry.assignIfChanged(\.wordCount, Int32(intValue(from: record[Self.fieldWordCount])))
                    entry.assignIfChanged(\.originalLength, Int32(intValue(from: record[Self.fieldOriginalLength])))
                    entry.assignIfChanged(\.compressionRatio, doubleValue(from: record[Self.fieldCompressionRatio]))
                    entry.assignIfChanged(\.confidence, doubleValue(from: record[Self.fieldConfidence]))
                    entry.assignIfChanged(\.processingTime, doubleValue(from: record[Self.fieldProcessingTime]))
                } else {
                    result.localItemsKeptAsNewer += 1
                }

                if let recordingId, let recording = recordingsById[recordingId] {
                    entry.assignIfChanged(\.recording, recording)

                    // Same rule as transcripts: `existing` is matched on summary
                    // id, so a cloud row from delete-and-regenerate arrives with
                    // nothing to compare against and would steal the recording's
                    // pointer. Arbitrate against whatever the recording currently
                    // points at before repointing it.
                    if Self.shouldRelinkRestoredRow(
                        candidateId: summaryId,
                        candidateTimestamp: localSummaryContentTimestamp(entry),
                        linkedId: recording.summaryId ?? recording.summary?.id,
                        linkedTimestamp: recording.summary.map(localSummaryContentTimestamp) ?? nil
                    ) {
                        recording.assignIfChanged(\.summary, entry)
                        recording.assignIfChanged(\.summaryId, summaryId)
                        // A linked summary is authoritative even when a stale "Not Started"
                        // cache arrives. Repair it so it cannot hide the accepted summary.
                        recording.assignIfChanged(\.summaryStatus, ProcessingStatus.completed.rawValue)
                    } else {
                        result.localItemsKeptAsNewer += 1
                    }
                }

                if let transcriptId, let transcript = transcriptsById[transcriptId] {
                    entry.assignIfChanged(\.transcript, transcript)
                }

                summariesById[summaryId] = entry
            }

            let hasContentBackupRecords =
                !recordingRecords.isEmpty ||
                !transcriptRecords.isEmpty ||
                !summaryRecords.isEmpty
            if !hasContentBackupRecords, !hadContentBackupRecords {
                // Try falling back to CloudKit summary-sync records.
                // Use try? so that CloudKit errors don't replace the more
                // helpful "run Backup Now" message below.
                let reviewItems = try await scanCloudOnlyReviewItems(appCoordinator: appCoordinator)
                result.itemsHeldForReview += reviewItems.count
            }

            if !backupRecordNamesHeldForReview.isEmpty {
                quarantinedBackupRecordNames = backupRecordNamesHeldForReview
            }
            result.itemsHeldForReview += heldReviewKeys.count

            if !hasContentBackupRecords, !hadContentBackupRecords,
               result.itemsHeldForReview == 0, reportsEmptyCloudAsError {
                let settingsSuffix = restoredSettings
                    ? " Settings were restored."
                    : ""
                throw NSError(
                    domain: "iCloudStorageManager",
                    code: 4005,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "No recordings, transcripts, or summaries backup records were found in iCloud." +
                            settingsSuffix +
                            " Run Backup Now on the source device and ensure both devices use the same app build channel (both Debug or both TestFlight/App Store)."
                    ]
                )
            }

            try context.save()
            recorder?.endPhase()

            result.settingsRestored = restoredSettings
            result.includedSensitiveSettings = restoredSensitiveSettings

            return result
        } catch {
            recorder?.endPhase()
            throw error
        }
    }

    private func restoreSummariesFromCloudIfAvailable(
        appCoordinator: AppDataCoordinator,
        existingSummaryIds: Set<UUID>
    ) async throws -> Int {
        // Try the paginated query first. Catch any thrown errors (e.g. non-queryable
        // schema fields) so we can fall through to the schema-safe path instead of
        // propagating the error to the call site where try? would silently return 0.
        var cloudSummaries: [EnhancedSummaryData]
        do {
            cloudSummaries = try await fetchAllSummariesFromCloud()
        } catch {
            AppLog.shared.iCloudSync("Query threw error (\(error.localizedDescription)), trying schema-safe record discovery", level: .error)
            cloudSummaries = []
        }

        // If the query returned nothing or threw, it may be a non-queryable schema issue.
        // Fall back to the schema-safe record-operation approach which uses
        // UUID scanning + zone change tracking instead of CKQuery.
        if cloudSummaries.isEmpty {
            AppLog.shared.iCloudSync("Query returned 0 summaries, trying schema-safe record discovery", level: .debug)
            cloudSummaries = (try? await fetchAllSummariesUsingRecordOperation(appCoordinator: appCoordinator)) ?? []
        }

        guard !cloudSummaries.isEmpty else {
            return 0
        }

        var restoredCount = 0
        for cloudSummary in cloudSummaries {
            if existingSummaryIds.contains(cloudSummary.id) {
                continue
            }

            let didPersist = try await createCoreDataSummary(from: cloudSummary, appCoordinator: appCoordinator)
            if didPersist {
                restoredCount += 1
            }
        }

        if restoredCount > 0 {
            AppLog.shared.iCloudSync("Restored \(restoredCount) summaries from CloudKit summary sync records")
        }

        return restoredCount
    }

    private func restoreSelectedLegacySummaryRecords(
        recordNames: [String],
        appCoordinator: AppDataCoordinator
    ) async throws -> Int {
        var restoredCount = 0
        let existingSummaryIds = Set(try appCoordinator.coreDataManager.getAllSummaries().compactMap { $0.id })
        let deletionTargets = try await fetchDeletionTargets()

        for recordName in recordNames {
            do {
                let recordID = CKRecord.ID(recordName: recordName)
                let fetchOutcome = try await cloudExecutor.fetch([recordID])
                recordMetrics(fetch: fetchOutcome)
                try fetchOutcome.throwIfIncomplete()
                guard let record = fetchOutcome.records[recordID] else { continue }
                guard record.recordType == CloudKitSummaryRecord.recordType else {
                    continue
                }
                let summary = try createEnhancedSummaryData(from: record)
                guard let summary = filterDeletedSummaryData(
                    [summary],
                    deletionTargets: deletionTargets
                ).first else {
                    continue
                }
                if existingSummaryIds.contains(summary.id) {
                    continue
                }
                let didPersist = try await createCoreDataSummary(from: summary, appCoordinator: appCoordinator)
                if didPersist {
                    restoredCount += 1
                }
            } catch let error as CKError where error.code == .unknownItem {
                continue
            }
        }

        if restoredCount > 0 {
            // Mark the work rather than running a whole backup here: the debounced
            // routine snapshot uploads these rows within seconds, and a restore of
            // one review item should not cost a full pass over the dataset.
            hasPendingLocalChanges = true
        }
        return restoredCount
    }

    /// Starts a metrics recorder for one run. Nothing user-visible is recorded —
    /// see `CloudSyncMetrics` for why the report is counts only.
    func beginRun(
        reason: CloudSyncReason,
        intent: CloudSyncIntent,
        queueDelaySeconds: TimeInterval = 0
    ) -> CloudSyncRunRecorder? {
        let recorder = CloudSyncRunRecorder(
            reason: reason,
            intent: intent,
            queueDelaySeconds: queueDelaySeconds,
            clock: syncClock,
            sink: syncMetricsSink
        )
        activeRunRecorder = recorder
        return recorder
    }

    func endRun(_ recorder: CloudSyncRunRecorder?, result: CloudSyncRunResultKind) {
        recorder?.finish(result)
        if activeRunRecorder === recorder {
            activeRunRecorder = nil
        }
    }

    /// Phases one and two of the barrier, run exactly once per operation: push this
    /// device's durable tombstones out, then apply everyone else's.
    func performDeletionPreflight(
        appCoordinator: AppDataCoordinator,
        recorder: CloudSyncRunRecorder?
    ) async throws -> CloudSyncPreflight {
        recorder?.begin(.flushOutboundTombstones)
        _ = try await flushPendingiCloudMutations(appCoordinator: appCoordinator)

        recorder?.begin(.applyInboundTombstones)
        let markers = try await applyiCloudDeletionMarkers(appCoordinator: appCoordinator)
        recorder?.endPhase()

        return CloudSyncPreflight(
            deletionTargets: markers.targets,
            markerApplication: markers.application
        )
    }

    /// Arms a single retry for when CloudKit's backoff window expires.
    ///
    /// A deferral is described to the caller as work that resumes by itself, and
    /// nothing else makes that true. In the default `.changesOnly` mode the
    /// periodic timer runs no routine reconcile, so an app left in the foreground
    /// with no further edit, activation, or network transition would sit on unsent
    /// local work and undiscovered remote changes long after the gate had opened.
    private func scheduleDeferredSyncRetry(
        until: Date,
        appCoordinator: AppDataCoordinator,
        reason: CloudSyncReason,
        afterLocalRemoval: Bool = false
    ) {
        guard isEnabled else { return }
        // Keep the earliest outstanding retry. Re-arming on every deferred request
        // would push the retry further out each time one arrived.
        if deferredSyncRetryTimer != nil, let armed = deferredSyncRetryTarget, armed <= until {
            return
        }

        deferredSyncRetryTimer?.invalidate()
        deferredSyncRetryTarget = until
        let delay = max(until.timeIntervalSinceNow, 0) + deferredSyncRetryLeeway
        AppLog.shared.iCloudSync(
            afterLocalRemoval
                ? "An item was removed during sync; retrying with current deletion intent"
                : "Sync deferred by CloudKit; retrying in \(Int(delay))s",
            level: .debug
        )
        deferredSyncRetryTimer = Timer.scheduledTimer(
            withTimeInterval: delay,
            repeats: false
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                await self.runDeferredSyncRetry(appCoordinator: appCoordinator, reason: reason)
            }
        }
    }

    /// The body of an armed retry, kept out of the timer closure so the offline
    /// path can be exercised.
    ///
    /// The window can open while the device is offline, and this is the only thing
    /// that brings a `.changesOnly` device back: the periodic path runs no routine
    /// reconcile in that mode, and the network-restored notification is posted only
    /// when there is durable local work — which a run that was checking for remote
    /// changes alone does not have. So an offline firing re-arms rather than
    /// returning, which used to consume the only retry there was.
    @MainActor
    func runDeferredSyncRetry(appCoordinator: AppDataCoordinator, reason: CloudSyncReason) async {
        deferredSyncRetryTimer = nil
        deferredSyncRetryTarget = nil
        guard isEnabled else { return }
        guard networkStatus.canSync else {
            scheduleDeferredSyncRetry(
                until: Date().addingTimeInterval(deferredSyncRetryOfflineInterval),
                appCoordinator: appCoordinator,
                reason: reason
            )
            return
        }
        do {
            _ = try await reconcileAllDataWithiCloud(appCoordinator: appCoordinator, reason: reason)
        } catch {
            AppLog.shared.iCloudSync(
                "Retry after a CloudKit backoff failed: \(error.localizedDescription)",
                level: .error
            )
        }
    }

    func cancelDeferredSyncRetry() {
        deferredSyncRetryTimer?.invalidate()
        deferredSyncRetryTimer = nil
        deferredSyncRetryTarget = nil
    }

    func reconcileAllDataWithiCloud(
        appCoordinator: AppDataCoordinator,
        reason: CloudSyncReason
    ) async throws -> CloudReconcileResult {
        guard isEnabled else {
            return CloudReconcileResult()
        }
        guard networkStatus.canSync else {
            throw NSError(
                domain: "iCloudStorageManager",
                code: 4010,
                userInfo: [NSLocalizedDescriptionKey: "Network unavailable."]
            )
        }
        if let deferredUntil = cloudExecutor.deferredUntil {
            // CloudKit asked for a long backoff. Saying "finished, nothing to do"
            // here would be a lie; the caller needs to know work is still pending.
            var deferredResult = CloudReconcileResult()
            deferredResult.wasDeferredUntil = deferredUntil
            armRetryIfDeferred(deferredResult, appCoordinator: appCoordinator)
            return deferredResult
        }

        var result = CloudReconcileResult()
        let outcome = try await operationCoordinator.submit(intent: .routineSnapshot) { [weak self] in
            guard let self else { return }
            result = try await self.performReconcile(appCoordinator: appCoordinator, reason: reason)
        }

        switch outcome {
        case .completed:
            // A run can start and still be turned away part way through.
            armRetryIfDeferred(result, appCoordinator: appCoordinator)
            return result
        case .joinedRunningOperation(let intent), .coalescedIntoFollowUp(let intent):
            // The work happened, but not as this request's own run. Reporting an
            // empty result as a success is what made bursts look free.
            result.wasCoalescedIntoRunningSync = true
            AppLog.shared.iCloudSync(
                "Sync request (\(reason.rawValue)) folded into a \(intent.rawValue) run already in progress",
                level: .debug
            )
            return result
        case .deferred(let until):
            result.wasDeferredUntil = until
            armRetryIfDeferred(result, appCoordinator: appCoordinator)
            return result
        }
    }

    /// Deliberately re-enters `reconcileAllDataWithiCloud` rather than the throttled
    /// trigger in `AppDataCoordinator`: a deferred run never advanced the maintenance
    /// clock, and the work it left behind is owed regardless of that window.
    private func armRetryIfDeferred(
        _ result: CloudReconcileResult,
        appCoordinator: AppDataCoordinator
    ) {
        guard let until = result.wasDeferredUntil else { return }
        scheduleDeferredSyncRetry(
            until: until,
            appCoordinator: appCoordinator,
            reason: .deferredRetry
        )
    }

    private func performReconcile(
        appCoordinator: AppDataCoordinator,
        reason: CloudSyncReason
    ) async throws -> CloudReconcileResult {
        isAutomaticCloudReconcileInProgress = true
        isAutomaticReconcileRunning = true
        let recorder = beginRun(reason: reason, intent: .routineSnapshot)
        defer {
            isAutomaticCloudReconcileInProgress = false
            isAutomaticReconcileRunning = false
        }

        var result = CloudReconcileResult()
        do {
            let options = currentCloudBackupOptions()

            let preflight = try await performDeletionPreflight(
                appCoordinator: appCoordinator,
                recorder: recorder
            )
            result.deletedLocalRecordings = preflight.markerApplication.deletedLocalItems
            result.deletedCloudRecords = preflight.markerApplication.deletedCloudRecords
            result.revivedLocalItems = preflight.markerApplication.revivedLocally

            let backupLeg = try await performBackup(
                appCoordinator: appCoordinator,
                options: options,
                preflight: preflight,
                recorder: recorder
            )
            result.backupResult = backupLeg.result

            _ = try await ensureActiveManifestMigrationScanIfNeeded(appCoordinator: appCoordinator)

            // The backup leg has just read the cloud and made it agree with this
            // device. Handing its snapshot to the restore leg is what keeps an
            // ordinary activation to one pass over the data instead of two.
            result.restoreResult = try await performRestore(
                appCoordinator: appCoordinator,
                includeAudioFiles: options.includeAudioFiles,
                restoreSettings: options.includeSettings,
                preflight: preflight,
                snapshot: backupLeg.snapshot,
                recorder: recorder,
                reportsEmptyCloudAsError: false
            )

            // The restore leg has just pointed every recording at the winning transcript and
            // summary, so any duplicate left behind is now safe to drop.
            recorder?.begin(.pruneDuplicates)
            let pruned = try pruneSupersededLocalDuplicates(appCoordinator: appCoordinator)
            result.prunedDuplicateItems = pruned.transcripts + pruned.summaries
            recorder?.endPhase()

            let restoredCount = result.restoreResult.recordingsRestored +
                result.restoreResult.transcriptsRestored +
                result.restoreResult.summariesRestored
            var message =
                "iCloud sync finished (\(reason.rawValue)): " +
                "\(result.backupResult.recordingsBackedUp) local recordings checked, " +
                "\(restoredCount) cloud items restored, " +
                "\(result.restoreResult.itemsHeldForReview) older iCloud items held for review, " +
                "\(result.deletedLocalRecordings) deleted items applied, " +
                "\(result.deletedCloudRecords) cloud records cleaned."
            if result.restoreResult.localItemsKeptAsNewer > 0 {
                message += " \(result.restoreResult.localItemsKeptAsNewer) newer local item" +
                    "\(result.restoreResult.localItemsKeptAsNewer == 1 ? "" : "s") kept over older iCloud copies."
            }
            if result.revivedLocalItems > 0 {
                message += " \(result.revivedLocalItems) item" +
                    "\(result.revivedLocalItems == 1 ? "" : "s") changed after being deleted elsewhere and were kept."
            }
            if result.prunedDuplicateItems > 0 {
                message += " \(result.prunedDuplicateItems) duplicate item" +
                    "\(result.prunedDuplicateItems == 1 ? "" : "s") removed."
            }
            await MainActor.run {
                self.lastMaintenanceMessage = message
                self.lastSyncDate = Date()
                UserDefaults.standard.set(self.lastSyncDate, forKey: "lastSyncDate")
            }
            // Throttle timestamps are recorded only here, after a complete run. A
            // failed pass must not buy itself fifteen quiet minutes.
            lastSuccessfulRoutineSyncDate = Date()
            hasPendingLocalChanges = false
            // Whatever an earlier backoff left owing has now been done.
            cancelDeferredSyncRetry()
            endRun(recorder, result: result.backupResult.wasSkippedNoChanges ? .skippedNoChanges : .succeeded)
            return result
        } catch is CloudSyncLocalRemovalError {
            endRun(recorder, result: .deferred)
            hasPendingLocalChanges = true
            let retryAt = syncClock.now.addingTimeInterval(1)
            result.wasDeferredUntil = retryAt
            scheduleDeferredSyncRetry(
                until: retryAt,
                appCoordinator: appCoordinator,
                reason: .userDeletion,
                afterLocalRemoval: true
            )
            return result
        } catch let deferral as CloudSyncDeferredError {
            // CloudKit asked this device to wait mid-run. That is not a failure and
            // not a completed sync: the pending work stays pending, the throttle
            // clock does not advance, and the caller is told when to come back.
            endRun(recorder, result: .deferred)
            result.wasDeferredUntil = deferral.until
            AppLog.shared.iCloudSync(
                "iCloud sync deferred mid-run for \(Int(deferral.until.timeIntervalSinceNow))s at CloudKit's request",
                level: .debug
            )
            return result
        } catch {
            endRun(recorder, result: .failed)
            throw error
        }
    }

    private func saveDeletionMarker(
        kind: CloudDeletionTargetKind,
        id: UUID,
        recordingId: UUID?,
        deletedAt: Date
    ) async throws {
        let recordID = CKRecord.ID(
            recordName: deletionMarkerRecordName(kind: kind, id: id)
        )
        let record = try await fetchOrCreateRecord(
            recordType: Self.backupDeletionRecordType,
            recordID: recordID)
        let parentRecordingId: UUID?
        switch kind {
        case .recording:
            parentRecordingId = id
        case .importedAudio:
            // Older clients treat any `recordingId` on a deletion marker as a
            // whole-recording tombstone. The imported-audio ID is already encoded
            // in its distinct record-name prefix, so leaving this field absent is
            // required for backward-compatible, non-destructive reads.
            parentRecordingId = nil
        case .transcript, .summary:
            parentRecordingId = recordingId
        }
        record[Self.fieldRecordingId] = parentRecordingId?.uuidString
        record[Self.fieldDeletedAt] = Self.resolvedDeletionTimestamp(
            existing: record[Self.fieldDeletedAt] as? Date,
            requested: deletedAt
        )
        record[Self.fieldDeviceIdentifier] = deviceIdentifier
        try await saveBackupRecord(record)
    }

    /// - Parameter deletedAt: when the user actually deleted the item. Queued
    ///   deletions replay their original request time so a marker that reaches
    ///   CloudKit days later cannot claim newer work on another device.
    func markRecordingDeletedIniCloud(
        recordingId: UUID,
        transcriptIds: [UUID],
        summaryIds: [UUID],
        deletedAt: Date = Date(),
        pendingMutation: PendingCloudMutation? = nil
    ) async throws {
        guard isEnabled else {
            enqueueRecordingDeletionForiCloud(
                recordingId: recordingId,
                transcriptIds: transcriptIds,
                summaryIds: summaryIds,
                requestedAt: deletedAt
            )
            return
        }

        let acknowledgementMutation = try acknowledgementSnapshot(
            pendingMutation: pendingMutation,
            fallback: PendingCloudMutation(
                kind: .recordingDeletion,
                targetId: recordingId,
                transcriptIds: transcriptIds,
                summaryIds: summaryIds,
                requestedAt: deletedAt
            )
        )
        try await validateiCloudAccountAvailability()

        try await saveDeletionMarker(
            kind: .recording,
            id: recordingId,
            recordingId: nil,
            deletedAt: acknowledgementMutation.requestedAt
        )

        let deletedCloudRecords = try await deleteCloudContentRecords(
            recordingId: recordingId,
            transcriptIds: acknowledgementMutation.transcriptIds,
            summaryIds: acknowledgementMutation.summaryIds
        )
        UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
        try acknowledgePendingCloudMutation(acknowledgementMutation)
        await MainActor.run {
            self.lastMaintenanceMessage = "Deleted item removed from iCloud sync records."
        }
        AppLog.shared.iCloudSync("Recorded iCloud deletion marker for \(recordingId.uuidString); removed \(deletedCloudRecords) cloud content records", level: .debug)
    }

    func markTranscriptDeletedIniCloud(
        transcriptId: UUID,
        recordingId: UUID? = nil,
        deletedAt: Date = Date(),
        pendingMutation: PendingCloudMutation? = nil
    ) async throws {
        guard isEnabled else {
            enqueueTranscriptRemovalFromiCloud(
                transcriptId: transcriptId,
                recordingId: recordingId,
                requestedAt: deletedAt
            )
            return
        }

        let acknowledgementMutation = try acknowledgementSnapshot(
            pendingMutation: pendingMutation,
            fallback: PendingCloudMutation(
                kind: .transcriptRemoval,
                targetId: transcriptId,
                recordingId: recordingId,
                requestedAt: deletedAt
            )
        )
        try await validateiCloudAccountAvailability()
        try await saveDeletionMarker(
            kind: .transcript,
            id: transcriptId,
            recordingId: acknowledgementMutation.recordingId,
            deletedAt: acknowledgementMutation.requestedAt
        )
        let deletedCloudRecords = try await deleteTranscriptContentRecords(
            transcriptId: transcriptId
        )
        UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
        try acknowledgePendingCloudMutation(acknowledgementMutation)
        await MainActor.run {
            self.lastMaintenanceMessage = "Deleted transcript removed from iCloud sync records."
        }
        AppLog.shared.iCloudSync(
            "Recorded iCloud transcript deletion marker for \(transcriptId.uuidString); removed \(deletedCloudRecords) cloud content records",
            level: .debug
        )
    }

    func markSummaryDeletedIniCloud(
        summaryId: UUID,
        recordingId: UUID? = nil,
        deletedAt: Date = Date(),
        pendingMutation: PendingCloudMutation? = nil
    ) async throws {
        guard isEnabled else {
            enqueueSummaryRemovalFromiCloud(
                summaryId: summaryId,
                recordingId: recordingId,
                requestedAt: deletedAt
            )
            return
        }

        let acknowledgementMutation = try acknowledgementSnapshot(
            pendingMutation: pendingMutation,
            fallback: PendingCloudMutation(
                kind: .summaryRemoval,
                targetId: summaryId,
                recordingId: recordingId,
                requestedAt: deletedAt
            )
        )
        try await validateiCloudAccountAvailability()
        try await saveDeletionMarker(
            kind: .summary,
            id: summaryId,
            recordingId: acknowledgementMutation.recordingId,
            deletedAt: acknowledgementMutation.requestedAt
        )
        let deletedCloudRecords = try await deleteSummaryContentRecords(
            summaryIds: [summaryId]
        )
        UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
        try acknowledgePendingCloudMutation(acknowledgementMutation)
        await MainActor.run {
            self.lastMaintenanceMessage = "Deleted summary removed from iCloud sync records."
        }
        AppLog.shared.iCloudSync(
            "Recorded iCloud summary deletion marker for \(summaryId.uuidString); removed \(deletedCloudRecords) cloud content records",
            level: .debug
        )
    }

    func removeSummaryContentFromiCloud(summaryId: UUID) async throws {
        try await markSummaryDeletedIniCloud(summaryId: summaryId)
    }

    func removeContentFromiCloud(
        recordingId: UUID,
        appCoordinator: AppDataCoordinator,
        pendingMutation: PendingCloudMutation? = nil
    ) async throws {
        guard isEnabled else {
            enqueueLocalOnlyCloudRemoval(recordingId: recordingId)
            return
        }

        try await validateiCloudAccountAvailability()

        let transcripts = try appCoordinator.coreDataManager.getAllTranscripts().filter {
            $0.recordingId == recordingId
        }
        let summaries = try appCoordinator.coreDataManager.getAllSummaries().filter {
            ($0.recordingId ?? $0.recording?.id) == recordingId
        }

        let acknowledgementMutation = try acknowledgementSnapshot(
            pendingMutation: pendingMutation,
            fallback: PendingCloudMutation(
                kind: .localOnlyRemoval,
                targetId: recordingId,
                requestedAt: Date()
            )
        )
        let deletedCloudRecords = try await deleteCloudContentRecords(
            recordingId: recordingId,
            transcriptIds: transcripts.compactMap(\.id),
            summaryIds: summaries.compactMap(\.id)
        )

        UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
        try acknowledgePendingCloudMutation(acknowledgementMutation)
        AppLog.shared.iCloudSync("Removed \(deletedCloudRecords) iCloud records for local-only recording \(recordingId.uuidString)", level: .debug)
    }

    private func currentCloudBackupOptions() -> CloudBackupOptions {
        let defaults = UserDefaults.standard
        let includeAudio = defaults.object(forKey: "iCloudBackupIncludeAudioFiles") != nil
            ? defaults.bool(forKey: "iCloudBackupIncludeAudioFiles")
            : false
        let includeSettings = defaults.object(forKey: "iCloudBackupIncludeSettings") != nil
            ? defaults.bool(forKey: "iCloudBackupIncludeSettings")
            : true
        let includeSensitive = defaults.object(forKey: "iCloudBackupIncludeSensitiveSettings") != nil
            ? defaults.bool(forKey: "iCloudBackupIncludeSensitiveSettings")
            : false

        return CloudBackupOptions(
            includeAudioFiles: includeAudio,
            includeSettings: includeSettings,
            includeSensitiveSettings: includeSettings && includeSensitive
        )
    }

    private var pendingCloudDeletionMarkers: [PendingCloudDeletionMarker] {
        pendingCloudMutations().compactMap { mutation in
            guard mutation.kind == .recordingDeletion else { return nil }
            return PendingCloudDeletionMarker(
                recordingId: mutation.targetId,
                transcriptIds: mutation.transcriptIds,
                summaryIds: mutation.summaryIds,
                requestedAt: mutation.requestedAt
            )
        }
    }

    private var pendingLocalOnlyCloudRemovals: [PendingLocalOnlyCloudRemoval] {
        pendingCloudMutations().compactMap { mutation in
            guard mutation.kind == .localOnlyRemoval else { return nil }
            return PendingLocalOnlyCloudRemoval(
                recordingId: mutation.targetId,
                requestedAt: mutation.requestedAt
            )
        }
    }

    private var pendingSummaryCloudRemovals: [PendingSummaryCloudRemoval] {
        pendingCloudMutations().compactMap { mutation in
            guard mutation.kind == .summaryRemoval else { return nil }
            return PendingSummaryCloudRemoval(
                summaryId: mutation.targetId,
                recordingId: mutation.recordingId,
                requestedAt: mutation.requestedAt
            )
        }
    }

    private var pendingTranscriptCloudRemovals: [PendingTranscriptCloudRemoval] {
        pendingCloudMutations().compactMap { mutation in
            guard mutation.kind == .transcriptRemoval else { return nil }
            return PendingTranscriptCloudRemoval(
                transcriptId: mutation.targetId,
                recordingId: mutation.recordingId,
                requestedAt: mutation.requestedAt
            )
        }
    }

    private var pendingImportedAudioRemovals: [PendingImportedAudioRemoval] {
        pendingCloudMutations().compactMap { mutation in
            guard mutation.kind == .importedAudioRemoval else { return nil }
            return PendingImportedAudioRemoval(
                recordingId: mutation.targetId,
                requestedAt: mutation.requestedAt
            )
        }
    }

    private func validatePendingRemovals(against snapshot: [PendingCloudMutation]) throws {
        let current = try readPendingCloudMutations()
        guard current.allSatisfy({ mutation in
            snapshot.contains { $0.matchesAcknowledgement(for: mutation) }
        }) else {
            UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
            throw CloudSyncLocalRemovalError()
        }
    }

    private func deletionTargetsIncludingPendingMutations(
        _ existing: CloudDeletionTargets
    ) throws -> CloudDeletionTargets {
        var targets = existing
        for mutation in try readPendingCloudMutations() {
            switch mutation.kind {
            case .recordingDeletion:
                targets.recordings.insert(mutation.targetId)
                targets.transcripts.formUnion(mutation.transcriptIds)
                targets.summaries.formUnion(mutation.summaryIds)
            case .transcriptRemoval:
                targets.transcripts.insert(mutation.targetId)
            case .summaryRemoval:
                targets.summaries.insert(mutation.targetId)
            case .importedAudioRemoval:
                targets.importedAudioRecordings.insert(mutation.targetId)
            case .localOnlyRemoval:
                // A Keep on This Device action must also beat a stale restore.
                targets.recordings.insert(mutation.targetId)
            }
        }
        return targets
    }

    private func removingImportedAudio(
        from records: [CKRecord],
        targets: CloudDeletionTargets
    ) -> [CKRecord] {
        records.map { record in
            guard let recordingId = decodeBackupRecordUUID(
                recordName: record.recordID.recordName,
                prefix: Self.backupRecordingRecordPrefix
            ), targets.importedAudioRecordings.contains(recordingId) else { return record }
            var changed = false
            clearImportedAudioFields(on: record, changed: &changed)
            return record
        }
    }

    /// Reads the outbox for a cloud decision. Migration and fetch failures remain
    /// throwing here; the forgiving wrapper below is only for status/UI queries.
    private func readPendingCloudMutations() throws -> [PendingCloudMutation] {
        if PendingCloudMutationStore.hasLegacyQueues() {
            _ = PendingCloudMutationStore.migrateLegacyQueuesIfNeeded(in: pendingMutationContext)
            guard !PendingCloudMutationStore.hasLegacyQueues() else {
                throw PendingCloudMutationReadError.legacyMigrationFailed
            }
        }
        guard let context = outboxContext else {
            throw PendingCloudMutationReadError.storeUnavailable
        }
        return try PendingCloudMutationStore.fetchAll(in: context)
    }

    private func pendingCloudMutations() -> [PendingCloudMutation] {
        do {
            return try readPendingCloudMutations()
        } catch {
            AppLog.shared.iCloudSync(
                "Could not read pending iCloud mutation outbox: \(error)",
                level: .error
            )
            return []
        }
    }

    /// Binds queue inspection to the coordinator's store before a sync run. The
    /// production coordinator normally shares this view context, while tests and
    /// previews deliberately use an isolated in-memory store. Any rows queued on
    /// the manager's previous context are copied first so changing the binding
    /// cannot strand an already-durable mutation.
    func bindPendingMutationContext(to context: NSManagedObjectContext) throws {
        guard context.persistentStoreCoordinator != nil else {
            throw PendingCloudMutationReadError.storeUnavailable
        }
        _ = PendingCloudMutationStore.migrateLegacyQueuesIfNeeded(in: context)
        guard !PendingCloudMutationStore.hasLegacyQueues() else {
            throw PendingCloudMutationReadError.legacyMigrationFailed
        }
        guard pendingMutationContext !== context else {
            _ = PendingCloudMutationStore.migrateLegacyQueuesIfNeeded(in: context)
            return
        }

        // Two contexts over one store already share every row, so there is nothing
        // to move — copying and then withdrawing the snapshots would delete the
        // very rows the copy just merged into.
        let sameStore = pendingMutationContext.persistentStoreCoordinator != nil &&
            pendingMutationContext.persistentStoreCoordinator === context.persistentStoreCoordinator
        guard !sameStore else {
            pendingMutationContext = context
            outboxContext = PendingCloudMutationStore.makeIsolatedContext(basedOn: context)
            _ = PendingCloudMutationStore.migrateLegacyQueuesIfNeeded(in: context)
            return
        }

        let previousOutboxContext = outboxContext
        let previousMutations: [PendingCloudMutation]
        do {
            previousMutations = try readPendingCloudMutations()
        } catch {
            AppLog.shared.iCloudSync(
                "Could not move pending iCloud mutations because the source outbox could not be read: \(error)",
                level: .error
            )
            throw error
        }

        // Both sides are outbox-only contexts, so neither the copy nor its rollback
        // can touch a caller's unsaved work — no unrelated-changes guard is needed,
        // and a busy view context can no longer strand a durable mutation.
        guard let destination = PendingCloudMutationStore.makeIsolatedContext(basedOn: context) else {
            AppLog.shared.iCloudSync(
                "Could not move pending iCloud mutations: the destination has no persistent store coordinator",
                level: .error
            )
            throw PendingCloudMutationReadError.storeUnavailable
        }

        if !previousMutations.isEmpty {
            do {
                for mutation in previousMutations {
                    try PendingCloudMutationStore.enqueue(
                        mutation,
                        in: destination,
                        preservingAcknowledgementID: true
                    )
                }
                if destination.hasChanges {
                    #if DEBUG
                    if let failure = pendingMutationSaveFailureForTesting { throw failure }
                    #endif
                    try destination.save()
                }
            } catch {
                destination.rollback()
                AppLog.shared.iCloudSync(
                    "Could not move pending iCloud mutations to the active Core Data store: \(error)",
                    level: .error
                )
                throw error
            }
        }

        pendingMutationContext = context
        outboxContext = destination

        // The destination is now durable. Remove only the snapshots that were
        // copied; a newer payload remains in the source store for its next binding.
        if !previousMutations.isEmpty, let previousOutboxContext {
            do {
                for mutation in previousMutations {
                    _ = try PendingCloudMutationStore.removeIfUnchanged(
                        mutation,
                        from: previousOutboxContext
                    )
                }
                if previousOutboxContext.hasChanges {
                    try previousOutboxContext.save()
                }
            } catch {
                previousOutboxContext.rollback()
                AppLog.shared.iCloudSync(
                    "Copied pending iCloud mutations but could not clear the previous store: \(error)",
                    level: .error
                )
            }
        }

        _ = PendingCloudMutationStore.migrateLegacyQueuesIfNeeded(in: context)
    }

    /// Applies outbox edits as one transaction on a context that holds nothing
    /// else.
    ///
    /// Saving `pendingMutationContext` directly meant every queue write also
    /// committed whatever unrelated edits the shared view context happened to be
    /// holding — and, worse, that a failure caused by one of *those* objects
    /// rolled the user's in-flight work away. `CoreDataManager.saveContext()`
    /// deliberately leaves a failed save's edits staged for a retry, so that was
    /// reachable. The delete paths still stage their intent inside the content
    /// transaction via `save(committing:)`; this is only for the standalone
    /// enqueue/acknowledge calls the sync legs make.
    @discardableResult
    private func applyPendingCloudMutationChanges(
        _ description: String,
        _ body: (NSManagedObjectContext) throws -> Void
    ) -> Bool {
        guard let context = outboxContext else {
            AppLog.shared.iCloudSync(
                "Could not \(description): the pending mutation store is unavailable",
                level: .error
            )
            return false
        }
        do {
            try body(context)
            if context.hasChanges {
                #if DEBUG
                if let injectedFailure = pendingMutationSaveFailureForTesting {
                    throw injectedFailure
                }
                #endif
                try context.save()
            }
            return true
        } catch {
            context.rollback()
            AppLog.shared.iCloudSync("Could not \(description): \(error)", level: .error)
            return false
        }
    }

    /// - Returns: whether the intent is now durable. Callers that reassure the
    ///   user their deletion will reach iCloud must not do so when this is false.
    @discardableResult
    private func enqueuePendingCloudMutation(_ mutation: PendingCloudMutation) -> Bool {
        applyPendingCloudMutationChanges("persist pending iCloud mutation") { context in
            try PendingCloudMutationStore.enqueue(mutation, in: context)
        }
    }

    /// Says the removal was not recorded, rather than letting the caller's
    /// success message claim work that is not queued. The local row is already
    /// gone in these paths, so silence here reads as "handled" when in fact the
    /// item can come back on the next reconcile.
    private func publishOutboxFailureMessage(_ subject: String) {
        publishMaintenanceMessage(
            "Could not record the iCloud removal for \(subject). It may reappear from iCloud until the deletion is recorded again."
        )
    }

    private func acknowledgementSnapshot(
        pendingMutation: PendingCloudMutation?,
        fallback: PendingCloudMutation
    ) throws -> PendingCloudMutation {
        if let pendingMutation {
            guard pendingMutation.kind == fallback.kind, pendingMutation.targetId == fallback.targetId else {
                throw PendingCloudMutationReadError.mutationIdentityMismatch
            }
            return pendingMutation
        }
        return try readPendingCloudMutations().first {
            $0.kind == fallback.kind && $0.targetId == fallback.targetId
        } ?? fallback
    }

    private func acknowledgePendingCloudMutation(_ mutation: PendingCloudMutation?) throws {
        guard let mutation else { return }
        let acknowledged = applyPendingCloudMutationChanges("acknowledge pending iCloud mutation") { context in
            _ = try PendingCloudMutationStore.removeIfUnchanged(mutation, from: context)
        }
        guard acknowledged else {
            // CloudKit may already have accepted the operation. The row remains in
            // the durable outbox and must be retried after the local store recovers;
            // swallowing this result falsely turns cloud success into completion.
            throw PendingCloudMutationAcknowledgementError.persistenceFailed
        }
    }

    private func clearPendingCloudMutation(
        kind: PendingCloudMutationKind,
        targetId: UUID
    ) {
        applyPendingCloudMutationChanges("clear pending iCloud mutation") { context in
            try PendingCloudMutationStore.remove(kind: kind, targetId: targetId, from: context)
        }
    }

    /// Publishes UI-only maintenance feedback after the current main-actor turn.
    /// Queue persistence must remain synchronous so deletion intent survives a crash,
    /// but publishing here during a SwiftUI update triggers undefined behavior.
    private func publishMaintenanceMessage(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.lastMaintenanceMessage = message
        }
    }

    func enqueueRecordingDeletionForiCloud(
        recordingId: UUID,
        transcriptIds: [UUID],
        summaryIds: [UUID],
        requestedAt: Date = Date()
    ) {
        // Withdrawal and enqueue in one transaction, the way
        // `DeferredDeletionEffects.stageCloudMutations` does it. As two saves, a
        // failure of the second left the imported-audio removal durably gone with
        // no recording deletion queued — the user's delete would never reach the
        // other devices, and the next reconcile would restore the recording.
        let queued = applyPendingCloudMutationChanges(
            "queue the iCloud deletion for \(recordingId.uuidString)"
        ) { context in
            try PendingCloudMutationStore.remove(
                kind: .importedAudioRemoval,
                targetId: recordingId,
                from: context
            )
            try PendingCloudMutationStore.enqueue(
                PendingCloudMutation(
                    kind: .recordingDeletion,
                    targetId: recordingId,
                    transcriptIds: transcriptIds,
                    summaryIds: summaryIds,
                    requestedAt: requestedAt
                ),
                in: context
            )
        }
        // Still drop the summaries locally either way: re-uploading rows the user
        // deleted is worse than an unrecorded tombstone.
        let deletedSummaryIds = Set(summaryIds)
        pendingSyncQueue.removeAll { summary in
            summary.recordingId == recordingId || deletedSummaryIds.contains(summary.id)
        }
        UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
        if !queued {
            publishOutboxFailureMessage("this recording")
        }
    }

    func enqueueLocalOnlyCloudRemoval(recordingId: UUID) {
        let queued = enqueuePendingCloudMutation(
            PendingCloudMutation(
                kind: .localOnlyRemoval,
                targetId: recordingId,
                requestedAt: Date()
            )
        )
        UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
        guard queued else {
            publishOutboxFailureMessage("this local-only recording")
            return
        }
        publishMaintenanceMessage("Existing iCloud copies for local-only recordings will be removed when iCloud sync is available.")
    }

    func enqueueSummaryRemovalFromiCloud(
        summaryId: UUID,
        recordingId: UUID? = nil,
        requestedAt: Date = Date()
    ) {
        let queued = enqueuePendingCloudMutation(
            PendingCloudMutation(
                kind: .summaryRemoval,
                targetId: summaryId,
                recordingId: recordingId,
                requestedAt: requestedAt
            )
        )
        pendingSyncQueue.removeAll { $0.id == summaryId }
        UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
        guard queued else {
            publishOutboxFailureMessage("a deleted summary")
            return
        }
        publishMaintenanceMessage("Deleted summaries will be removed from iCloud sync records when iCloud sync is available.")
    }

    func enqueueTranscriptRemovalFromiCloud(
        transcriptId: UUID,
        recordingId: UUID? = nil,
        requestedAt: Date = Date()
    ) {
        let queued = enqueuePendingCloudMutation(
            PendingCloudMutation(
                kind: .transcriptRemoval,
                targetId: transcriptId,
                recordingId: recordingId,
                requestedAt: requestedAt
            )
        )
        UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
        guard queued else {
            publishOutboxFailureMessage("a deleted transcript")
            return
        }
        publishMaintenanceMessage("Deleted transcripts will be removed from iCloud sync records when iCloud sync is available.")
    }

    /// Records an explicit user request to remove an imported recording's temporary
    /// audio while retaining its summary. A missing local file is otherwise treated
    /// as an environmental condition and must not clear a healthy cloud asset.
    func enqueueImportedAudioRemovalFromiCloud(
        recordingId: UUID,
        requestedAt: Date = Date()
    ) {
        let queued = enqueuePendingCloudMutation(
            PendingCloudMutation(
                kind: .importedAudioRemoval,
                targetId: recordingId,
                requestedAt: requestedAt
            )
        )
        UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
        guard queued else {
            publishOutboxFailureMessage("deleted imported audio")
            return
        }
        publishMaintenanceMessage("Deleted imported audio will be removed from iCloud sync records when iCloud sync is available.")
    }

    func clearPendingLocalOnlyCloudRemoval(recordingId: UUID) {
        clearPendingCloudMutation(kind: .localOnlyRemoval, targetId: recordingId)
    }

    func clearPendingSummaryRemoval(summaryId: UUID) {
        clearPendingCloudMutation(kind: .summaryRemoval, targetId: summaryId)
    }

    func clearPendingTranscriptRemoval(transcriptId: UUID) {
        clearPendingCloudMutation(kind: .transcriptRemoval, targetId: transcriptId)
    }

    func clearPendingImportedAudioRemoval(recordingId: UUID) {
        clearPendingCloudMutation(kind: .importedAudioRemoval, targetId: recordingId)
    }

    func clearPendingRecordingDeletion(recordingId: UUID) {
        clearPendingCloudMutation(kind: .recordingDeletion, targetId: recordingId)
    }

    /// Removes the cloud audio and placeholder relationships for an imported item
    /// after the user explicitly deleted its temporary audio. This is deliberately
    /// separate from `CloudAudioAssetPolicy.skippedMissingSource`: an absent file
    /// can be an ordinary device condition, while this queue is an intentional
    /// destructive action that must survive an offline period.
    private func markImportedAudioRemovedInCloud(
        _ pendingRemoval: PendingImportedAudioRemoval,
        pendingMutation: PendingCloudMutation? = nil
    ) async throws {
        let acknowledgementMutation = try acknowledgementSnapshot(
            pendingMutation: pendingMutation,
            fallback: PendingCloudMutation(
                kind: .importedAudioRemoval,
                targetId: pendingRemoval.recordingId,
                requestedAt: pendingRemoval.requestedAt
            )
        )
        let recordID = CKRecord.ID(
            recordName: makeBackupRecordName(
                prefix: Self.backupRecordingRecordPrefix,
                id: pendingRemoval.recordingId
            )
        )

        // The marker goes up before the content is touched, exactly as it does for a
        // recording, transcript, or summary deletion. Clearing only the cloud fields
        // told the other devices nothing: they kept their local `recordingURL` and
        // their placeholder file, and — because an absent `audioSignature` is what
        // puts a recording into `recordingsNeedingAudioOnly` — the clear itself
        // invited them to re-upload the asset on their next pass.
        try await saveDeletionMarker(
            kind: .importedAudio,
            id: pendingRemoval.recordingId,
            recordingId: nil,
            deletedAt: acknowledgementMutation.requestedAt
        )

        let fetchOutcome = try await cloudExecutor.fetch([recordID])
        recordMetrics(fetch: fetchOutcome)
        try fetchOutcome.throwIfIncomplete()

        guard let record = fetchOutcome.records[recordID] else {
            // The recording was already removed from CloudKit. There is no asset
            // left for this intent to clear, so the durable work is complete.
            try acknowledgePendingCloudMutation(acknowledgementMutation)
            return
        }

        var changed = false
        clearAudioBackupFields(on: record, changed: &changed)

        // The audio removal is an explicit destructive intent, but it must not
        // turn a newer edit into an older record just because this device's
        // deletion marker arrived late. Preserve newer metadata and only clear
        // the audio fields in that case; the normal backup arbitration then keeps
        // the newer cloud relationships and processing state as well.
        let cloudTimestamp = backupRecordContentTimestamp(
            record,
            keys: Self.recordingContentTimestampKeys
        )
        let shouldApplyRemovalMetadata = Self.shouldUploadLocalVersion(
            localTimestamp: pendingRemoval.requestedAt,
            cloudTimestamp: cloudTimestamp
        )
        if shouldApplyRemovalMetadata {
            updateStringField(Self.fieldRecordingURL, value: nil, on: record, changed: &changed)
            updateStringField(Self.fieldTranscriptId, value: nil, on: record, changed: &changed)
            updateStringField(
                Self.fieldTranscriptionStatus,
                value: ProcessingStatus.notStarted.rawValue,
                on: record,
                changed: &changed
            )
            updateDateField(
                Self.fieldLastModified,
                value: pendingRemoval.requestedAt,
                on: record,
                changed: &changed
            )
        } else {
            AppLog.shared.iCloudSync(
                "Preserved newer cloud metadata while removing imported audio for " +
                    "\(pendingRemoval.recordingId.uuidString)",
                level: .debug
            )
        }
        markBackupRecordActive(record, changed: &changed)

        guard changed else {
            try acknowledgePendingCloudMutation(acknowledgementMutation)
            return
        }

        let saveOutcome = try await saveBackupRecords([record])
        let settledRecord = saveOutcome.settledRecords.first { $0.recordID == recordID }
        guard let settledRecord, !hasAudioBackupFields(settledRecord) else {
            // Do not report completion until a server winner without the old asset
            // has been observed. The next sync will retry the durable intent.
            throw CloudSyncUnsettledRecordsError(recordCount: 1)
        }

        try acknowledgePendingCloudMutation(acknowledgementMutation)
        AppLog.shared.iCloudSync(
            "Recorded imported audio removal for \(pendingRemoval.recordingId.uuidString)",
            level: .debug
        )
    }

    /// Entry point for a deletion the user just made.
    ///
    /// Tombstone saves, content deletes, and manifest edits are writes like any
    /// other: run outside the coordinator, a flush can save a tombstone after an
    /// erase has already enumerated the zone, leaving that content in the account
    /// while the erase reports success. Callers already inside a coordinated run
    /// use `flushPendingiCloudMutations` directly — that is the preflight phase of
    /// the run they are in.
    @discardableResult
    func flushPendingiCloudDeletions(
        appCoordinator: AppDataCoordinator
    ) async throws -> (deletions: Int, localOnlyRemovals: Int, summaryRemovals: Int) {
        var result: (deletions: Int, localOnlyRemovals: Int, summaryRemovals: Int) = (0, 0, 0)
        try await operationCoordinator.submit(
            intent: .deletionFlush,
            allowJoiningRunningOperation: false,
            coalescesWithEquivalentRequests: false
        ) { [weak self] in
            guard let self else { return }
            result = try await self.flushPendingiCloudMutations(appCoordinator: appCoordinator)
        }
        return result
    }

    @discardableResult
    func flushPendingiCloudMutations(appCoordinator: AppDataCoordinator) async throws -> (deletions: Int, localOnlyRemovals: Int, summaryRemovals: Int) {
        try bindPendingMutationContext(to: appCoordinator.coreDataManager.managedObjectContext)
        guard isEnabled else {
            return (0, 0, 0)
        }

        var flushedDeletions = 0
        var flushedLocalOnlyRemovals = 0
        var flushedSummaryRemovals = 0
        var flushedTranscriptRemovals = 0
        var flushedImportedAudioRemovals = 0

        // Snapshot once. Each operation acknowledges the exact payload and local
        // fence it sent; a later enqueue for the same target therefore remains for
        // the next run. A failed outbox read throws before any CloudKit mutation.
        for mutation in try readPendingCloudMutations() {
            switch mutation.kind {
            case .recordingDeletion:
                try await markRecordingDeletedIniCloud(
                    recordingId: mutation.targetId,
                    transcriptIds: mutation.transcriptIds,
                    summaryIds: mutation.summaryIds,
                    deletedAt: mutation.requestedAt,
                    pendingMutation: mutation
                )
                flushedDeletions += 1

            case .transcriptRemoval:
                try await markTranscriptDeletedIniCloud(
                    transcriptId: mutation.targetId,
                    recordingId: mutation.recordingId,
                    deletedAt: mutation.requestedAt,
                    pendingMutation: mutation
                )
                flushedTranscriptRemovals += 1

            case .summaryRemoval:
                try await markSummaryDeletedIniCloud(
                    summaryId: mutation.targetId,
                    recordingId: mutation.recordingId,
                    deletedAt: mutation.requestedAt,
                    pendingMutation: mutation
                )
                flushedSummaryRemovals += 1

            case .localOnlyRemoval:
                guard let recording = try appCoordinator.coreDataManager.fetchRecording(id: mutation.targetId) else {
                    try acknowledgePendingCloudMutation(mutation)
                    continue
                }
                guard recording.isCloudSyncDisabled else {
                    try acknowledgePendingCloudMutation(mutation)
                    continue
                }

                try await removeContentFromiCloud(
                    recordingId: mutation.targetId,
                    appCoordinator: appCoordinator,
                    pendingMutation: mutation
                )
                flushedLocalOnlyRemovals += 1

            case .importedAudioRemoval:
                try await markImportedAudioRemovedInCloud(
                    PendingImportedAudioRemoval(
                        recordingId: mutation.targetId,
                        requestedAt: mutation.requestedAt
                    ),
                    pendingMutation: mutation
                )
                flushedImportedAudioRemovals += 1
            }
        }

        if flushedDeletions > 0 || flushedLocalOnlyRemovals > 0 ||
            flushedTranscriptRemovals > 0 || flushedSummaryRemovals > 0 ||
            flushedImportedAudioRemovals > 0 {
            AppLog.shared.iCloudSync(
                "Flushed pending iCloud mutations - deletions: \(flushedDeletions), " +
                    "local-only removals: \(flushedLocalOnlyRemovals), " +
                    "transcript removals: \(flushedTranscriptRemovals), " +
                    "summary removals: \(flushedSummaryRemovals), " +
                    "imported audio removals: \(flushedImportedAudioRemovals)",
                level: .debug
            )
        }

        return (flushedDeletions, flushedLocalOnlyRemovals, flushedSummaryRemovals)
    }

    /// Durable outbound work: tombstones and removals that must reach CloudKit
    /// before this device can claim to be in sync.
    var pendingCloudDeletionCount: Int {
        pendingCloudDeletionMarkers.count +
            pendingTranscriptCloudRemovals.count +
            pendingSummaryCloudRemovals.count +
            pendingLocalOnlyCloudRemovals.count +
            pendingImportedAudioRemovals.count
    }

    #if DEBUG
    var pendingCloudDeletionCountForTesting: Int {
        pendingCloudDeletionMarkers.count
    }

    var pendingLocalOnlyRemovalCountForTesting: Int {
        pendingLocalOnlyCloudRemovals.count
    }

    var pendingSummaryRemovalCountForTesting: Int {
        pendingSummaryCloudRemovals.count
    }

    var pendingTranscriptRemovalCountForTesting: Int {
        pendingTranscriptCloudRemovals.count
    }

    var pendingImportedAudioRemovalCountForTesting: Int {
        pendingImportedAudioRemovals.count
    }

    func pendingCloudDeletionRequestedAtForTesting(recordingId: UUID) -> Date? {
        pendingCloudDeletionMarkers.first { $0.recordingId == recordingId }?.requestedAt
    }

    func clearPendingCloudMutationsForTesting() {
        applyPendingCloudMutationChanges("clear pending cloud mutations for testing") { context in
            try PendingCloudMutationStore.removeAll(in: context)
        }
        // A manager that has never been bound still points at the process-wide
        // default store. Clearing only the bound store therefore did nothing for
        // rows queued through a differently-bound manager, and the next
        // `bindPendingMutationContext` copied them forward into the following
        // test. Cheap to clear both; this is a DEBUG-only hook.
        let defaultContext = PersistenceController.shared.container.viewContext
        if defaultContext.persistentStoreCoordinator !== pendingMutationContext.persistentStoreCoordinator,
           let defaultOutbox = PendingCloudMutationStore.makeIsolatedContext(basedOn: defaultContext) {
            do {
                try PendingCloudMutationStore.removeAll(in: defaultOutbox)
                if defaultOutbox.hasChanges { try defaultOutbox.save() }
            } catch {
                defaultOutbox.rollback()
                AppLog.shared.iCloudSync(
                    "Could not clear the default store's pending cloud mutations for testing: \(error)",
                    level: .error
                )
            }
        }
        for key in PendingCloudMutationStore.legacyQueueKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
    #endif

    /// Applies inbound tombstones and reports which ids remain deleted.
    ///
    /// The surviving targets are returned rather than refetched: this used to run
    /// once per leg, and each leg then queried the same deletion records again, so
    /// one reconcile paid for the marker scan four times over.
    private func applyiCloudDeletionMarkers(
        appCoordinator: AppDataCoordinator
    ) async throws -> (application: DeletionMarkerApplication, targets: CloudDeletionTargets) {
        try await validateiCloudAccountAvailability()

        let deletionRecords = try await fetchBackupRecords(
            recordType: Self.backupDeletionRecordType)
        guard !deletionRecords.isEmpty else {
            // No marker is in the cloud, so none this device issued is still
            // live. Forgetting them here matters: a marker retired or withdrawn
            // elsewhere while this device was away would otherwise stay "issued",
            // and the next delete of the same item — same record name — would be
            // filtered as a replay instead of issued explicitly.
            Self.saveIssuedDeletionMarkerIdentities([])
            return (DeletionMarkerApplication(), CloudDeletionTargets())
        }

        /// A marker that survived the withdrawal check, kept alongside the record it
        /// came from so the marker itself can be retired once it has done its job.
        struct ApplicableMarker {
            let target: CloudDeletionTarget
            let recordID: CKRecord.ID
            /// The marker's own `deletedAt`, or nil when the field is unusable. A
            /// marker whose age cannot be established is never retired.
            let deletedAt: Date?
        }

        var application = DeletionMarkerApplication()
        var targets = CloudDeletionTargets()
        var plan = CloudDeletionPlan()
        var applicableMarkers: [ApplicableMarker] = []

        // MARK: Decide first, against local state alone

        for record in deletionRecords {
            guard let target = decodeDeletionTarget(record: record) else {
                continue
            }

            if try shouldWithdrawDeletionMarker(for: target, appCoordinator: appCoordinator) {
                // The later edit wins, and because the marker goes before this
                // reconcile's backup leg runs, the surviving item uploads again for
                // every device.
                plan.markerIDsToWithdraw.insert(record.recordID)
                application.revivedLocally += 1
                AppLog.shared.iCloudSync(
                    "Kept \(target.kind.rawValue) \(target.id.uuidString) that changed after it was " +
                        "deleted on another device; withdrew the iCloud deletion marker"
                )
                continue
            }

            applicableMarkers.append(
                ApplicableMarker(
                    target: target,
                    recordID: record.recordID,
                    deletedAt: record[Self.fieldDeletedAt] as? Date
                )
            )

            switch target.kind {
            case .recording:
                targets.recordings.insert(target.id)
            case .transcript:
                targets.transcripts.insert(target.id)
            case .summary:
                targets.summaries.insert(target.id)
            case .importedAudio:
                targets.importedAudioRecordings.insert(target.id)
            }
        }

        // MARK: One read of the cloud, one batch of writes
        //
        // Every marker resolves against the same cloud state, so the manifest and
        // the legacy summary records are read once for the whole set. Reading them
        // inside the loop is what made this phase fetch ten thousand records for a
        // hundred and fifty live ones, and spend six minutes doing it.
        // Markers this device has already issued once. A replay is filtered against
        // the manifest instead of re-sending its deletes as explicit ids. A marker
        // is identified by its name *and* its deletion time: names are derived from
        // the target id, so a later delete of the same item reuses the name, and it
        // must be a first application again.
        let issuedMarkerIdentities = Self.loadIssuedDeletionMarkerIdentities()
        func identity(_ marker: ApplicableMarker) -> String {
            Self.deletionMarkerIdentity(recordName: marker.recordID.recordName, deletedAt: marker.deletedAt)
        }
        func isFirstApplication(_ marker: ApplicableMarker) -> Bool {
            !issuedMarkerIdentities.contains(identity(marker))
        }

        var workspace: CloudDeletionWorkspace?
        if !applicableMarkers.isEmpty {
            // Only a recording or a transcript can still be referenced by a legacy
            // summary record; a summary's own legacy record is named after the
            // summary and needs no scan to find. An imported-audio marker only
            // removes a field and must not trigger the expensive legacy scan.
            // Replays scan too: an older client can still create a legacy record
            // after this device's first pass, and the absence memo keeps it cheap.
            let needsLegacyRecords = applicableMarkers.contains { marker in
                switch marker.target.kind {
                case .recording, .transcript:
                    return true
                case .summary, .importedAudio:
                    return false
                }
            }
            workspace = try await makeDeletionWorkspace(needsLegacySummaryRecords: needsLegacyRecords)
        }

        let localPresence = try makeLocalDeletionTargetPresence(
            for: applicableMarkers.map(\.target),
            appCoordinator: appCoordinator
        )

        if let workspace {
            for marker in applicableMarkers {
                try applyDeletionMarker(
                    marker.target,
                    isFirstApplication: isFirstApplication(marker),
                    appCoordinator: appCoordinator,
                    workspace: workspace,
                    localPresence: localPresence,
                    plan: &plan,
                    application: &application
                )
            }
        }

        // MARK: Retire markers that have nothing left to say
        //
        // A marker exists so other devices learn about a delete they did not see.
        // Nothing ever removed them, so every delete the user had ever made was
        // replayed on every sync and this phase grew without bound. Past the
        // retention window, with the target already gone from this device, replaying
        // a marker buys nothing.
        //
        // Presence is re-read for the aged candidates only. `localPresence` is the
        // state from *before* the apply pass, so a marker whose target this very
        // pass deleted would still look present and miss its retirement — and with
        // the throttle advanced by the completed run, it could then sit unretired
        // for a maintenance interval, replaying on every other device. Re-reading
        // is three fetches, and only when something is actually old enough to go.
        let agedMarkers = applicableMarkers.filter { marker in
            guard let deletedAt = marker.deletedAt else { return false }
            return syncClock.now.timeIntervalSince(deletedAt) > Self.deletionMarkerRetentionInterval
        }
        if !agedMarkers.isEmpty {
            let presenceAfterApplying = try makeLocalDeletionTargetPresence(
                for: agedMarkers.map(\.target),
                appCoordinator: appCoordinator
            )
            for marker in agedMarkers where !presenceAfterApplying.holds(marker.target) {
                plan.expiredMarkerIDsToRetire.insert(marker.recordID)
            }
        }

        let commit = try await commitDeletionPlan(plan, workspace: workspace)
        application.deletedCloudRecords = commit.removedRecords
        application.clearedCloudReferences = commit.clearedReferences
        // Only after the whole plan committed: a failed run must issue its markers
        // explicitly again. Pruning to the markers still in the cloud forgets the
        // retired and withdrawn ones, so the set never outgrows the marker list.
        Self.saveIssuedDeletionMarkerIdentities(
            Self.issuedDeletionMarkerIdentitiesAfterCommit(
                applicableMarkerIdentities: applicableMarkers.map(identity),
                retiredMarkerIdentities: applicableMarkers
                    .filter { plan.expiredMarkerIDsToRetire.contains($0.recordID) }
                    .map(identity)
            )
        )

        if application.didChangeAnything {
            let deletedLocalCount = application.deletedLocalItems
            let deletedCloudCount = application.deletedCloudRecords
            var messageParts: [String] = []
            if deletedLocalCount > 0 || deletedCloudCount > 0 {
                messageParts.append(
                    "Applied \(deletedLocalCount) iCloud deletion\(deletedLocalCount == 1 ? "" : "s") to this device and cleaned \(deletedCloudCount) cloud record\(deletedCloudCount == 1 ? "" : "s")."
                )
            }
            let clearedCount = application.clearedCloudReferences
            if clearedCount > 0 {
                messageParts.append(
                    "Updated \(clearedCount) cloud record\(clearedCount == 1 ? "" : "s") that referenced deleted content."
                )
            }
            if application.revivedLocally > 0 {
                messageParts.append(
                    "Kept \(application.revivedLocally) item\(application.revivedLocally == 1 ? "" : "s") that changed after being deleted on another device."
                )
            }
            let message = messageParts.joined(separator: " ")
            await MainActor.run {
                self.lastMaintenanceMessage = message
            }
            NotificationCenter.default.post(name: NSNotification.Name("iCloudReconcileCompleted"), object: nil)
        }

        if application.revivedLocally > 0 {
            // Those items must upload again, so the skip-if-unchanged shortcut cannot
            // be allowed to short-circuit the backup leg that follows.
            UserDefaults.standard.removeObject(forKey: Self.backupStateSignatureKey)
        }

        return (application, targets)
    }

    /// True when the marker's target was edited on this device after the delete, so
    /// the later edit wins and the tombstone should be withdrawn.
    private func shouldWithdrawDeletionMarker(
        for target: CloudDeletionTarget,
        appCoordinator: AppDataCoordinator
    ) throws -> Bool {
        switch target.kind {
        case .recording:
            guard let recording = try appCoordinator.coreDataManager.fetchRecording(id: target.id),
                  recording.isCloudSyncDisabled == false else {
                return false
            }
            return Self.shouldReviveLocallyModifiedItem(
                localTimestamp: localRecordingContentTimestamp(recording),
                deletedAt: target.deletedAt
            )
        case .transcript:
            guard let transcript = try appCoordinator.coreDataManager.fetchTranscript(id: target.id),
                  try parentRecording(of: transcript, appCoordinator: appCoordinator)?.isCloudSyncDisabled != true else {
                return false
            }
            return Self.shouldReviveLocallyModifiedItem(
                localTimestamp: localTranscriptContentTimestamp(transcript),
                deletedAt: target.deletedAt
            )
        case .summary:
            guard let summary = try appCoordinator.coreDataManager.fetchSummary(id: target.id),
                  try parentRecording(of: summary, appCoordinator: appCoordinator)?.isCloudSyncDisabled != true else {
                return false
            }
            return Self.shouldReviveLocallyModifiedItem(
                localTimestamp: summary.generatedAt,
                deletedAt: target.deletedAt
            )
        case .importedAudio:
            // Deliberately never withdrawn, and the one exception to the revive rule
            // the other three kinds follow.
            //
            // Those tombstone a row, so `lastModified` moving past the delete really
            // is evidence the user edited the thing that was deleted. This one
            // tombstones the audio link, and the recording row carries the only
            // timestamp there is — so a rename, a re-summary, or the restore leg
            // stamping the cloud's own value back down all read as "edited after the
            // delete" and would put the placeholder right back. That is the loop this
            // marker exists to break.
            //
            // Nothing is lost by refusing: re-importing audio creates a new recording
            // row with its own id, which no marker names. The marker retires on its
            // own once every device has dropped the URL and the retention window has
            // passed.
            return false
        }
    }

    /// Adds one inbound tombstone's cloud work to the run's plan and applies its
    /// local half. Nothing here touches the network: the plan is issued once, for
    /// every marker together, by `commitDeletionPlan`.
    private func applyDeletionMarker(
        _ target: CloudDeletionTarget,
        isFirstApplication: Bool,
        appCoordinator: AppDataCoordinator,
        workspace: CloudDeletionWorkspace,
        localPresence: LocalDeletionTargetPresence,
        plan: inout CloudDeletionPlan,
        application: inout DeletionMarkerApplication
    ) throws {
        // The cloud half of the plan is recorded for every marker; only a target
        // this device still holds is worth a row fetch. A replayed marker whose
        // target went away weeks ago is the common case, and it used to pay one
        // anyway.
        let holdsTargetLocally = localPresence.holds(target)
        switch target.kind {
        case .recording:
            planRecordingContentDeletion(
                recordingId: target.id,
                transcriptIds: [],
                summaryIds: [],
                isExplicit: isFirstApplication,
                workspace: workspace,
                into: &plan
            )

            guard holdsTargetLocally,
                  let recording = try appCoordinator.coreDataManager.fetchRecording(id: target.id),
                  recording.isCloudSyncDisabled == false else {
                return
            }
            do {
                // Applying someone else's tombstone, so do not raise one of our own
                // on the way back out.
                try appCoordinator.coreDataManager.deleteRecording(
                    id: target.id,
                    enqueueCloudDeletion: false
                )
                application.deletedLocalItems += 1
            } catch CoreDataDeletionError.recordingNotFound {
                // Already gone locally — the marker has nothing left to apply.
            } catch {
                throw error
            }

        case .transcript:
            planTranscriptContentDeletion(transcriptId: target.id, isExplicit: isFirstApplication, into: &plan)

            guard holdsTargetLocally,
                  let transcript = try appCoordinator.coreDataManager.fetchTranscript(id: target.id),
                  try parentRecording(of: transcript, appCoordinator: appCoordinator)?.isCloudSyncDisabled != true else {
                return
            }
            do {
                // Applying another device's marker; raising one of our own would
                // re-create the tombstone after a revive withdrew it.
                try appCoordinator.coreDataManager.deleteTranscript(
                    id: target.id,
                    enqueueCloudDeletion: false
                )
            } catch {
                throw error
            }
            if try appCoordinator.coreDataManager.fetchTranscript(id: target.id) == nil {
                application.deletedLocalItems += 1
            }

        case .summary:
            planSummaryContentDeletion(summaryIds: [target.id], isExplicit: isFirstApplication, into: &plan)

            guard holdsTargetLocally,
                  let summary = try appCoordinator.coreDataManager.fetchSummary(id: target.id),
                  try parentRecording(of: summary, appCoordinator: appCoordinator)?.isCloudSyncDisabled != true else {
                return
            }
            do {
                // deleteSummary removes the attachment files itself, but only once
                // the row deletion has committed. Doing it here first destroyed the
                // user's notes even when that save rolled back.
                try appCoordinator.coreDataManager.deleteSummary(
                    id: target.id,
                    enqueueCloudDeletion: false
                )
            } catch {
                throw error
            }
            if try appCoordinator.coreDataManager.fetchSummary(id: target.id) == nil {
                application.deletedLocalItems += 1
            }

        case .importedAudio:
            // No cloud work is planned here. The device that made the deletion owns
            // clearing the cloud record, and `markImportedAudioRemovedInCloud`
            // retries until CloudKit has settled a record without the asset. This
            // marker exists purely so the *other* devices drop their copy — the half
            // that was missing, and the reason a deleted placeholder was uploaded
            // again on the next pass and restored on the device that deleted it.
            guard let recording = try appCoordinator.coreDataManager.fetchRecording(id: target.id),
                  recording.isCloudSyncDisabled == false else {
                return
            }
            do {
                // Applying another device's marker; raising one of our own would
                // re-create the tombstone after a revive withdrew it.
                let cleared = try appCoordinator.coreDataManager.applyImportedAudioRemoval(
                    recordingId: target.id,
                    requestedAt: target.deletedAt
                )
                if cleared {
                    application.deletedLocalItems += 1
                }
            } catch {
                application.importedAudioRemovalsFailed.insert(target.id)
                AppLog.shared.iCloudSync(
                    "Failed to apply iCloud imported audio removal locally for \(target.id.uuidString): \(error)",
                    level: .error
                )
            }
        }
    }

    /// Which of a marker set's targets this device still holds, read in three
    /// fetches rather than two per marker.
    ///
    /// A marker replays on every sync until its retention window closes, so the
    /// common case by far is a target that went away weeks ago. Both the apply pass
    /// and the retirement pass asked Core Data about each one individually, on the
    /// main-actor view context, every run — the same per-tombstone shape that was
    /// already fixed on the cloud side of this phase and never on the local side.
    struct LocalDeletionTargetPresence {
        var recordings: Set<UUID> = []
        var transcripts: Set<UUID> = []
        var summaries: Set<UUID> = []
        /// Recordings that still point at an audio file. Only `.importedAudio`
        /// markers read this, and they care about the link, not the row.
        var recordingsWithAudio: Set<UUID> = []

        func holds(_ target: CloudDeletionTarget) -> Bool {
            switch target.kind {
            case .recording: return recordings.contains(target.id)
            case .transcript: return transcripts.contains(target.id)
            case .summary: return summaries.contains(target.id)
            case .importedAudio: return recordingsWithAudio.contains(target.id)
            }
        }
    }

    private func makeLocalDeletionTargetPresence(
        for targets: [CloudDeletionTarget],
        appCoordinator: AppDataCoordinator
    ) throws -> LocalDeletionTargetPresence {
        var presence = LocalDeletionTargetPresence()
        guard !targets.isEmpty else { return presence }

        let coreDataManager = appCoordinator.coreDataManager
        var recordingIds = Set<UUID>()
        var transcriptIds = Set<UUID>()
        var summaryIds = Set<UUID>()
        for target in targets {
            switch target.kind {
            case .recording, .importedAudio: recordingIds.insert(target.id)
            case .transcript: transcriptIds.insert(target.id)
            case .summary: summaryIds.insert(target.id)
            }
        }

        presence.recordings = try coreDataManager.existingRecordingIDs(in: recordingIds)
        presence.transcripts = try coreDataManager.existingTranscriptIDs(in: transcriptIds)
        presence.summaries = try coreDataManager.existingSummaryIDs(in: summaryIds)

        // Only the handful that both exist and are named by an `.importedAudio`
        // marker need the row itself, to read `recordingURL`.
        let importedAudioIds = Set(
            targets.filter { $0.kind == .importedAudio }.map(\.id)
        ).intersection(presence.recordings)
        for recordingId in importedAudioIds {
            if try coreDataManager.fetchRecording(id: recordingId)?.recordingURL != nil {
                presence.recordingsWithAudio.insert(recordingId)
            }
        }
        return presence
    }

    private func parentRecording(
        of transcript: TranscriptEntry,
        appCoordinator: AppDataCoordinator
    ) throws -> RecordingEntry? {
        if let recording = transcript.recording {
            return recording
        }
        guard let recordingId = transcript.recordingId else { return nil }
        return try appCoordinator.coreDataManager.fetchRecording(id: recordingId)
    }

    private func parentRecording(
        of summary: SummaryEntry,
        appCoordinator: AppDataCoordinator
    ) throws -> RecordingEntry? {
        if let recording = summary.recording {
            return recording
        }
        guard let recordingId = summary.recordingId else { return nil }
        return try appCoordinator.coreDataManager.fetchRecording(id: recordingId)
    }

    private func fetchDeletionTargets() async throws -> CloudDeletionTargets {
        let deletionRecords = try await fetchBackupRecords(
            recordType: Self.backupDeletionRecordType)
        var targets = CloudDeletionTargets()
        for record in deletionRecords {
            guard let target = decodeDeletionTarget(record: record) else { continue }
            switch target.kind {
            case .recording:
                targets.recordings.insert(target.id)
            case .transcript:
                targets.transcripts.insert(target.id)
            case .summary:
                targets.summaries.insert(target.id)
            case .importedAudio:
                targets.importedAudioRecordings.insert(target.id)
            }
        }
        return targets
    }

    /// Reads, once, everything the deletion planners resolve against.
    ///
    /// A run may be applying one tombstone or a hundred; they all decide against the
    /// same cloud state, so this is read per run rather than per marker.
    private func makeDeletionWorkspace(
        needsLegacySummaryRecords: Bool
    ) async throws -> CloudDeletionWorkspace {
        var workspace = CloudDeletionWorkspace()

        // The manifest names every live record, so the children of a deleted
        // recording are found without a scan.
        //
        // This read must not be swallowed. Failing it quietly deleted the recording
        // and left its transcript and summary in the cloud, where the next restore
        // brings them back as orphans — and the durable deletion entry, believing
        // itself finished, would not try again.
        workspace.manifestRecords = try await fetchBackupRecordsFromContentIndex(
            desiredKeys: Self.deletionWorkspaceKeys
        )
        // Only an *untrusted* manifest earns a scan. Falling back whenever the
        // transcript and summary lists came back empty put two full-type queries on
        // the routine tombstone path for every library that simply has no
        // transcripts yet — the scan CLAUDE.md reserves for a missing or untrusted
        // manifest, repair, and diagnostics.
        if !workspace.manifestRecords.isTrusted {
            // Nothing names the children by id, so the scan is the only way to find
            // them, and a deletion that leaves orphans behind is worse than one
            // scan on a path this rare. Recordings are scanned with them:
            // `applyDeletionPlan` clears the transcript and summary references on
            // those records, and leaving that list empty meant every recording in
            // the cloud kept pointing at content this run had just deleted.
            workspace.manifestRecords.recordings = try await fetchBackupRecords(
                recordType: Self.backupRecordingRecordType,
                desiredKeys: Self.deletionWorkspaceKeys
            )
            workspace.manifestRecords.transcripts = try await fetchBackupRecords(
                recordType: Self.backupTranscriptRecordType)
            workspace.manifestRecords.summaries = try await fetchBackupRecords(
                recordType: Self.backupSummaryRecordType)
        }

        // `legacySummarySyncRecords` is a full type scan, and its own documentation
        // says nothing on the routine path calls it — but `needsLegacySummaryRecords`
        // is true for recording/transcript markers. A completed empty scan is
        // remembered briefly; it must expire because another device can create a
        // legacy record after this device's scan.
        if needsLegacySummaryRecords, !Self.legacySummaryRecordsKnownAbsent {
            workspace.legacySummaryRecords = try await legacySummarySyncRecords()
        }
        return workspace
    }

    /// Adds a recording and everything hanging off it to the run's delete batch.
    ///
    /// `isExplicit` is true for a deletion request and for a marker's first
    /// application on this device: its ids are issued even when a stale manifest
    /// does not list them yet. A replayed marker passes false, so its ids are
    /// filtered against the manifest like any other replay — tagging replays as
    /// explicit re-sent every tombstone's deletes on every sync for the whole
    /// retention window.
    private func planRecordingContentDeletion(
        recordingId: UUID,
        transcriptIds: [UUID],
        summaryIds: [UUID],
        isExplicit: Bool,
        workspace: CloudDeletionWorkspace,
        into plan: inout CloudDeletionPlan
    ) {
        let recordingRecordName = makeBackupRecordName(
            prefix: Self.backupRecordingRecordPrefix,
            id: recordingId
        )
        let recordingRecordID = CKRecord.ID(recordName: recordingRecordName)
        plan.recordIDsToDelete.insert(recordingRecordID)
        if isExplicit {
            plan.explicitlyTargetedRecordIDs.insert(recordingRecordID)
        }
        plan.recordingRecordNamesToUnindex.insert(recordingRecordName)

        var transcriptRecordNames = Set(
            transcriptIds.map { makeBackupRecordName(prefix: Self.backupTranscriptRecordPrefix, id: $0) }
        )
        var summaryRecordNames = Set(
            summaryIds.map { makeBackupRecordName(prefix: Self.backupSummaryRecordPrefix, id: $0) }
        )
        for record in workspace.manifestRecords.transcripts
        where backupRecordBelongsToRecording(record, recordingId: recordingId) {
            transcriptRecordNames.insert(record.recordID.recordName)
        }
        for record in workspace.manifestRecords.summaries
        where backupRecordBelongsToRecording(record, recordingId: recordingId) {
            summaryRecordNames.insert(record.recordID.recordName)
        }

        let explicitlyTargetedTranscriptRecordIDs = transcriptIds.map {
            CKRecord.ID(recordName: makeBackupRecordName(prefix: Self.backupTranscriptRecordPrefix, id: $0))
        }
        let explicitlyTargetedSummaryRecordIDs = summaryIds.map {
            CKRecord.ID(recordName: makeBackupRecordName(prefix: Self.backupSummaryRecordPrefix, id: $0))
        }
        if isExplicit {
            plan.explicitlyTargetedRecordIDs.formUnion(explicitlyTargetedTranscriptRecordIDs)
            plan.explicitlyTargetedRecordIDs.formUnion(explicitlyTargetedSummaryRecordIDs)
        }
        plan.recordIDsToDelete.formUnion(transcriptRecordNames.map { CKRecord.ID(recordName: $0) })
        plan.recordIDsToDelete.formUnion(summaryRecordNames.map { CKRecord.ID(recordName: $0) })
        plan.transcriptRecordNamesToUnindex.formUnion(transcriptRecordNames)
        plan.summaryRecordNamesToUnindex.formUnion(summaryRecordNames)

        // Legacy `CD_EnhancedSummary` records predate the manifest, so they are
        // matched out of the run's single scan rather than looked up by id.
        let explicitlyTargetedLegacySummaryRecordIDs = summaryIds.map {
            CKRecord.ID(recordName: $0.uuidString)
        }
        if isExplicit {
            plan.recordIDsToDelete.formUnion(explicitlyTargetedLegacySummaryRecordIDs)
            plan.explicitlyTargetedRecordIDs.formUnion(explicitlyTargetedLegacySummaryRecordIDs)
        }
        for record in workspace.legacySummaryRecords
        where record[CloudKitSummaryRecord.recordingIdField] as? String == recordingId.uuidString {
            plan.recordIDsToDelete.insert(record.recordID)
        }
    }

    private func planTranscriptContentDeletion(
        transcriptId: UUID,
        isExplicit: Bool,
        into plan: inout CloudDeletionPlan
    ) {
        let recordName = makeBackupRecordName(prefix: Self.backupTranscriptRecordPrefix, id: transcriptId)
        let recordID = CKRecord.ID(recordName: recordName)
        plan.recordIDsToDelete.insert(recordID)
        if isExplicit {
            plan.explicitlyTargetedRecordIDs.insert(recordID)
        }
        plan.transcriptRecordNamesToUnindex.insert(recordName)
        // The parent and summary references go in the same cloud mutation. Otherwise
        // a device restoring only the cloud backup could recreate a dangling
        // transcript link after the transcript record was removed.
        plan.clearedTranscriptIds.insert(transcriptId.uuidString)
    }

    private func planSummaryContentDeletion(
        summaryIds: [UUID],
        isExplicit: Bool,
        into plan: inout CloudDeletionPlan
    ) {
        for summaryId in summaryIds {
            let recordName = makeBackupRecordName(prefix: Self.backupSummaryRecordPrefix, id: summaryId)
            let recordID = CKRecord.ID(recordName: recordName)
            plan.recordIDsToDelete.insert(recordID)
            plan.summaryRecordNamesToUnindex.insert(recordName)
            if isExplicit {
                plan.explicitlyTargetedRecordIDs.insert(recordID)
            }
            // A summary's legacy sync record is named after the summary itself, so it
            // is the one legacy record that needs no scan to find. Legacy ids are
            // never indexed and pass the manifest filter by design, replay or not:
            // an older client can still write one after this device's first pass.
            let legacyRecordID = CKRecord.ID(recordName: summaryId.uuidString)
            plan.recordIDsToDelete.insert(legacyRecordID)
            if isExplicit {
                plan.explicitlyTargetedRecordIDs.insert(legacyRecordID)
            }
            // The recording's scalar relationship and lifecycle status have to go too,
            // or a restore resurrects a dangling summary reference from the parent.
            plan.clearedSummaryIds.insert(summaryId.uuidString)
        }
    }

    /// Issues everything a run's deletions add up to: one batched delete, one
    /// manifest delta, and one save for the relationships that had to be cleared.
    private func commitDeletionPlan(
        _ plan: CloudDeletionPlan,
        workspace: CloudDeletionWorkspace?
    ) async throws -> CloudDeletionCommitResult {
        var result = try await applyDeletionPlan(plan, workspace: workspace)

        // Retiring an expired marker in the same non-atomic batch as the records it
        // authorises risks the worst possible half: CloudKit takes the marker and
        // permanently refuses one content record, the run throws before the manifest
        // is updated, and the surviving record is still indexed — so the next sync
        // restores data the user deleted, with no marker left to say otherwise. A
        // marker that lives one cycle longer costs a single extra delete.
        if !plan.expiredMarkerIDsToRetire.isEmpty {
            activeRunRecorder?.addDeletePlan(retiredMarkers: plan.expiredMarkerIDsToRetire.count)
        }
        result.removedRecords += try await deleteExistingCloudRecords(
            Array(plan.expiredMarkerIDsToRetire)
        )
        return result
    }

    /// The subset of a plan's content deletes that could still remove something.
    ///
    /// A tombstone replays on every sync until its retention window closes, and it
    /// used to re-issue the same record ids each time — sixty-odd deletes of records
    /// CloudKit had removed weeks earlier, on every routine run. The manifest names
    /// every live record, so a manifest-managed name it no longer holds is provably
    /// already gone and the request buys nothing. Explicit ids from the deletion
    /// request are retained because content and manifest writes are not atomic: a
    /// first-time delete can target a name the stale manifest does not list yet.
    ///
    /// Two deliberate exceptions. Legacy `CD_EnhancedSummary` ids were never indexed,
    /// so the manifest cannot vouch for them: they are filtered only against what
    /// is known about legacy records (`liveLegacyRecordNames`), and pass through
    /// when nothing is. And an untrusted manifest never claimed to name everything,
    /// so nothing is filtered against it.
    private static func contentRecordIDsWorthDeleting(
        _ plan: CloudDeletionPlan,
        workspace: CloudDeletionWorkspace?
    ) -> [CKRecord.ID] {
        guard let workspace, workspace.manifestRecords.isTrusted else {
            return Array(plan.recordIDsToDelete)
        }
        let manifest = workspace.manifestRecords.manifest
        let indexed = manifest.recordings
            .union(manifest.transcripts)
            .union(manifest.summaries)
        let liveLegacy = liveLegacyRecordNames(in: workspace)
        return plan.recordIDsToDelete.filter { recordID in
            if plan.explicitlyTargetedRecordIDs.contains(recordID) {
                return true
            }
            let name = recordID.recordName
            let isManifestManaged = manifestManagedRecordPrefixes.contains { name.hasPrefix($0) }
            if isManifestManaged {
                return indexed.contains(name)
            }
            return liveLegacy.map { $0.contains(name) } ?? true
        }
    }

    /// The legacy `CD_EnhancedSummary` records known to exist, or nil when this
    /// run does not know.
    ///
    /// A replayed summary tombstone names its legacy record on every sync, and
    /// those deletes used to be issued every time — fourteen or fifteen a pass on
    /// an account whose scan had just found no legacy records at all. A scan from
    /// this run lists them exactly; the absence memo says there are none, and it
    /// expires and is cleared by any legacy write, so an older client's later
    /// record is still found. Without either, nothing is known and every legacy
    /// id is issued as before.
    private static func liveLegacyRecordNames(in workspace: CloudDeletionWorkspace) -> Set<String>? {
        if !workspace.legacySummaryRecords.isEmpty {
            return Set(workspace.legacySummaryRecords.map(\.recordID.recordName))
        }
        return legacySummaryRecordsKnownAbsent ? [] : nil
    }

    /// What a plan's content deletes are made of, counted the same way
    /// `contentRecordIDsWorthDeleting` decides them.
    ///
    /// `deleted=91`, run after run, is either two devices trading uploads and
    /// deletions forever or ninety-one tombstone replays costing nothing — opposite
    /// problems behind one number. `alreadyGone=` was meant to separate them and
    /// cannot: it only counts a delete CloudKit *failed* as missing, and CloudKit
    /// reports deleting an absent record as success. The origin of each delete does
    /// separate them, and it is known here without asking the server anything.
    struct CloudDeleteComposition: Equatable {
        var suppressedAsAlreadyGone = 0
        /// Manifest-managed records the manifest still lists: a real removal.
        var indexedContent = 0
        /// Markers a later local edit withdrew. They ride in the same batched
        /// delete as the content ids, so leaving them out let a withdrawal-only run
        /// report `deleted=N` with no origin at all.
        var withdrawnMarkers = 0
        var explicit = 0
        var legacySummaries = 0
        var retiredMarkers = 0
        var untrustedManifest = 0
    }

    /// Takes the plan's data rather than the plan, so it stays a pure function the
    /// tests can drive without the private planning types.
    /// `indexedRecordNames` is nil when the manifest is not trusted.
    static func deleteComposition(
        recordIDsToDelete: Set<CKRecord.ID>,
        explicitlyTargetedRecordIDs: Set<CKRecord.ID>,
        expiredMarkerCount: Int,
        withdrawnMarkerCount: Int,
        indexedRecordNames: Set<String>?,
        liveLegacyRecordNames: Set<String>? = nil
    ) -> CloudDeleteComposition {
        var composition = CloudDeleteComposition()
        composition.retiredMarkers = expiredMarkerCount
        composition.withdrawnMarkers = withdrawnMarkerCount

        guard let indexed = indexedRecordNames else {
            // Nothing was filtered, so nothing can be called provably gone.
            composition.untrustedManifest = recordIDsToDelete.count
            return composition
        }

        for recordID in recordIDsToDelete {
            if explicitlyTargetedRecordIDs.contains(recordID) {
                composition.explicit += 1
                continue
            }
            let name = recordID.recordName
            let isManifestManaged = manifestManagedRecordPrefixes.contains { name.hasPrefix($0) }
            if !isManifestManaged {
                // Legacy `CD_EnhancedSummary` ids were never indexed. They are
                // issued unless the legacy records are known and this one is not
                // among them — the same decision `contentRecordIDsWorthDeleting`
                // makes — and an issued one is still reported by origin, because a
                // steady `deleted=` made of these looks alarming when it is inert.
                if let liveLegacyRecordNames, !liveLegacyRecordNames.contains(name) {
                    composition.suppressedAsAlreadyGone += 1
                } else {
                    composition.legacySummaries += 1
                }
            } else if indexed.contains(name) {
                // Issued, and the manifest says the record is live. This is the one
                // origin that means content is genuinely going away, so leaving it
                // out made `deleted=` rise with no `deleteOrigin[...]` to explain it
                // — hiding exactly the case the breakdown exists to expose.
                composition.indexedContent += 1
            } else {
                composition.suppressedAsAlreadyGone += 1
            }
        }
        return composition
    }

    private func applyDeletionPlan(
        _ plan: CloudDeletionPlan,
        workspace: CloudDeletionWorkspace?
    ) async throws -> CloudDeletionCommitResult {
        var result = CloudDeletionCommitResult()
        let trustedManifest = workspace.flatMap { workspace -> Set<String>? in
            guard workspace.manifestRecords.isTrusted else { return nil }
            let manifest = workspace.manifestRecords.manifest
            return manifest.recordings.union(manifest.transcripts).union(manifest.summaries)
        }
        let composition = Self.deleteComposition(
            recordIDsToDelete: plan.recordIDsToDelete,
            explicitlyTargetedRecordIDs: plan.explicitlyTargetedRecordIDs,
            expiredMarkerCount: plan.expiredMarkerIDsToRetire.count,
            withdrawnMarkerCount: plan.markerIDsToWithdraw.count,
            indexedRecordNames: trustedManifest,
            liveLegacyRecordNames: workspace.flatMap { workspace in
                workspace.manifestRecords.isTrusted ? Self.liveLegacyRecordNames(in: workspace) : nil
            }
        )
        // Everything below rides in the batch issued on the next line.
        // `composition.retiredMarkers` deliberately does not: those go out in a
        // second batch from `commitDeletionPlan`, after stages that can throw, and
        // reporting them here let a failed run claim `deleteOrigin[markers=N]` for
        // a delete that was never issued.
        activeRunRecorder?.addDeletePlan(
            suppressedAsAlreadyGone: composition.suppressedAsAlreadyGone,
            indexedContent: composition.indexedContent,
            withdrawnMarkers: composition.withdrawnMarkers,
            explicit: composition.explicit,
            legacySummaries: composition.legacySummaries,
            untrustedManifest: composition.untrustedManifest
        )
        result.removedRecords = try await deleteExistingCloudRecords(
            Self.contentRecordIDsWorthDeleting(plan, workspace: workspace)
                + Array(plan.markerIDsToWithdraw)
        )

        guard let workspace else {
            return result
        }

        // Only names the manifest actually holds are worth a delta. Sending the rest
        // would rewrite `content_index` on every sync that saw an old tombstone, for
        // no change at all.
        try await removeBackupRecordNamesFromContentIndex(
            recordingRecordNames: Array(
                plan.recordingRecordNamesToUnindex.intersection(workspace.manifestRecords.manifest.recordings)
            ),
            transcriptRecordNames: Array(
                plan.transcriptRecordNamesToUnindex.intersection(workspace.manifestRecords.manifest.transcripts)
            ),
            summaryRecordNames: Array(
                plan.summaryRecordNamesToUnindex.intersection(workspace.manifestRecords.manifest.summaries)
            )
        )

        guard !plan.clearedTranscriptIds.isEmpty || !plan.clearedSummaryIds.isEmpty else {
            return result
        }

        // A record this plan is deleting must never be written back. The manifest is
        // read once at the top of the run, so a recording removed by one marker is
        // still in that snapshot when a later marker clears a reference to it.
        func survives(_ record: CKRecord) -> Bool {
            !plan.recordIDsToDelete.contains(record.recordID)
        }

        let recordingsToClear = workspace.manifestRecords.recordings.filter { record in
            survives(record) && (plan.clearsTranscript(on: record) || plan.clearsSummary(on: record))
        }
        // Recording records arrive without their audio assets, so the ones that need
        // editing are refetched in full before being written back. A record that
        // disappeared between the workspace read and this refetch is already gone;
        // never fall back to saving its partial workspace copy.
        let fullRecordings = try await fullRecordingRecords(for: recordingsToClear.map(\.recordID))

        var recordsToSave: [CKRecord] = []
        for partialRecord in recordingsToClear {
            guard let record = fullRecordings[partialRecord.recordID] else { continue }
            var shouldSave = false
            if plan.clearsTranscript(on: record) {
                updateStringField(Self.fieldTranscriptId, value: nil, on: record, changed: &shouldSave)
                updateStringField(
                    Self.fieldTranscriptionStatus,
                    value: ProcessingStatus.notStarted.rawValue,
                    on: record,
                    changed: &shouldSave
                )
            }
            if plan.clearsSummary(on: record) {
                updateStringField(Self.fieldSummaryId, value: nil, on: record, changed: &shouldSave)
                updateStringField(
                    Self.fieldSummaryStatus,
                    value: ProcessingStatus.notStarted.rawValue,
                    on: record,
                    changed: &shouldSave
                )
            }
            if shouldSave {
                updateDateField(Self.fieldLastModified, value: syncClock.now, on: record, changed: &shouldSave)
                recordsToSave.append(record)
            }
        }

        let summariesToClear = workspace.manifestRecords.summaries.filter { record in
            survives(record) && plan.clearsTranscript(on: record)
        }
        // The workspace intentionally fetched summaries with only planner fields.
        // Refetch the complete records before clearing their transcript references,
        // otherwise saving this partial copy can erase summary text and payload.
        let fullSummaries = try await fullSummaryRecords(for: summariesToClear.map(\.recordID))
        for partialRecord in summariesToClear {
            guard let record = fullSummaries[partialRecord.recordID] else { continue }
            var shouldSave = false
            updateStringField(Self.fieldTranscriptId, value: nil, on: record, changed: &shouldSave)
            updateDateField(Self.fieldLastModified, value: syncClock.now, on: record, changed: &shouldSave)
            if shouldSave {
                recordsToSave.append(record)
            }
        }

        try await saveBackupRecords(recordsToSave)
        // These records were kept and rewritten, not removed. Folding them into the
        // removal count told the user their delete had cleaned records it never
        // touched — the same inaccuracy `deleteExistingCloudRecords` avoids by
        // reporting only what was really there.
        result.clearedReferences += recordsToSave.count

        // A legacy summary record may still point at a removed transcript. Keep the
        // summary, but clear that relationship so legacy restore cannot recreate it.
        var legacyRecordsToSave: [CKRecord] = []
        for record in workspace.legacySummaryRecords where survives(record) {
            guard let transcriptIdString = record[CloudKitSummaryRecord.transcriptIdField] as? String,
                  plan.clearedTranscriptIds.contains(transcriptIdString) else {
                continue
            }
            record[CloudKitSummaryRecord.transcriptIdField] = nil
            record[CloudKitSummaryRecord.lastModifiedField] = syncClock.now
            legacyRecordsToSave.append(record)
        }
        if !legacyRecordsToSave.isEmpty {
            // This is part of the same deletion contract as the indexed records.
            // A failed reference clear must keep the caller's durable mutation
            // queued; acknowledging the tombstone here would let restore recreate
            // a legacy summary that still points at the deleted transcript.
            try await saveBackupRecords(legacyRecordsToSave)
            result.clearedReferences += legacyRecordsToSave.count
        }

        return result
    }

    private func deleteCloudContentRecords(
        recordingId: UUID,
        transcriptIds: [UUID],
        summaryIds: [UUID]
    ) async throws -> Int {
        let workspace = try await makeDeletionWorkspace(needsLegacySummaryRecords: true)
        var plan = CloudDeletionPlan()
        planRecordingContentDeletion(
            recordingId: recordingId,
            transcriptIds: transcriptIds,
            summaryIds: summaryIds,
            isExplicit: true,
            workspace: workspace,
            into: &plan
        )
        return try await commitDeletionPlan(plan, workspace: workspace).removedRecords
    }

    private func deleteTranscriptContentRecords(
        transcriptId: UUID
    ) async throws -> Int {
        let workspace = try await makeDeletionWorkspace(needsLegacySummaryRecords: true)
        var plan = CloudDeletionPlan()
        planTranscriptContentDeletion(transcriptId: transcriptId, isExplicit: true, into: &plan)
        return try await commitDeletionPlan(plan, workspace: workspace).removedRecords
    }

    private func deleteSummaryContentRecords(
        summaryIds: [UUID]
    ) async throws -> Int {
        let workspace = try await makeDeletionWorkspace(needsLegacySummaryRecords: false)
        var plan = CloudDeletionPlan()
        planSummaryContentDeletion(summaryIds: summaryIds, isExplicit: true, into: &plan)
        return try await commitDeletionPlan(plan, workspace: workspace).removedRecords
    }

    /// Deletes in one batch and reports how many records were really there. The
    /// count is shown to the user, so an already-absent record must not inflate it —
    /// but it is still a success, not a failure, and never a reason to fetch first.
    private func deleteExistingCloudRecords(_ recordIDs: [CKRecord.ID]) async throws -> Int {
        guard !recordIDs.isEmpty else { return 0 }

        let outcome = try await cloudExecutor.delete(recordIDs)
        recordMetrics(modify: outcome)
        try outcome.throwIfIncomplete()
        return outcome.deleted.count - outcome.alreadyAbsent.count
    }

    private func fetchLegacySummarySyncRecords() async throws -> [CKRecord] {
        try await legacySummarySyncRecords()
    }

    /// The legacy `CD_EnhancedSummary` records predate the manifest, so there is no
    /// known-ID list for them and a query is the only way to find them. Compatibility
    /// paths only — nothing on the routine path calls this.
    /// Remembers a recently completed scan that found no legacy records. The memo is
    /// deliberately short-lived: another device can create a legacy record after
    /// this device scans, so a permanent per-device absence claim is unsafe.
    ///
    /// It describes *one account*, and the key is device-wide, so it also has to be
    /// dropped whenever the signed-in account can have changed. Otherwise signing
    /// into a second account inside the TTL suppresses its first scan, and a
    /// tombstone replayed in that window leaves that account's legacy records in
    /// place for the next restore to pull back as orphaned summaries. Both triggers
    /// are needed: `CKAccountChanged` covers a switch while the app is running, and
    /// the launch-time clear covers a switch made while it was not.
    /// `nonisolated`, like the two accessors below, so the `CKAccountChanged`
    /// observer can clear the memo without hopping to the main actor. Both are
    /// immutable value types, so there is nothing for that to race with.
    nonisolated private static let legacySummaryRecordsAbsentAtKey = "iCloudLegacySummaryRecordsAbsentAtV2"
    nonisolated private static let legacySummaryRecordsAbsenceTTL: TimeInterval = 15 * 60

    // MARK: - Issued deletion markers

    /// V2 stores identities (name + deletion time); V1 stored bare names, which
    /// could not tell a reused marker name from the marker it replaced.
    nonisolated static let issuedDeletionMarkerIdentitiesKey = "iCloudIssuedDeletionMarkerIdentitiesV2"
    nonisolated private static let legacyIssuedDeletionMarkerNamesKey = "iCloudIssuedDeletionMarkerNames"

    /// One marker's identity: its record name and its `deletedAt`, to the
    /// millisecond. A marker re-created for a later delete of the same item has
    /// the same name and a later time. A marker with no usable time is
    /// identified by name alone.
    nonisolated static func deletionMarkerIdentity(recordName: String, deletedAt: Date?) -> String {
        guard let deletedAt else { return "\(recordName)@undated" }
        return "\(recordName)@\(Int64(deletedAt.timeIntervalSince1970 * 1000))"
    }

    /// Identities of the deletion markers this device has applied and issued at
    /// least once. Device-local: every device issues a marker explicitly on its
    /// own first pass.
    nonisolated static func loadIssuedDeletionMarkerIdentities(
        defaults: UserDefaults = .standard
    ) -> Set<String> {
        // The V1 set named markers without their time; it is dropped rather than
        // trusted, which costs one explicit pass per live marker.
        defaults.removeObject(forKey: legacyIssuedDeletionMarkerNamesKey)
        return Set(defaults.stringArray(forKey: issuedDeletionMarkerIdentitiesKey) ?? [])
    }

    nonisolated static func saveIssuedDeletionMarkerIdentities(
        _ identities: Set<String>,
        defaults: UserDefaults = .standard
    ) {
        if identities.isEmpty {
            defaults.removeObject(forKey: issuedDeletionMarkerIdentitiesKey)
        } else {
            defaults.set(identities.sorted(), forKey: issuedDeletionMarkerIdentitiesKey)
        }
    }

    /// The issued set after a committed run: every marker the run applied, minus
    /// the ones it retired. Markers withdrawn or retired elsewhere are absent
    /// from `applicableMarkerIdentities` and drop out on their own, and a run
    /// that finds no markers at all empties the set.
    nonisolated static func issuedDeletionMarkerIdentitiesAfterCommit(
        applicableMarkerIdentities: [String],
        retiredMarkerIdentities: [String]
    ) -> Set<String> {
        Set(applicableMarkerIdentities).subtracting(retiredMarkerIdentities)
    }

    nonisolated static var legacySummaryRecordsKnownAbsent: Bool {
        guard let absentAt = UserDefaults.standard.object(forKey: legacySummaryRecordsAbsentAtKey) as? Date else {
            return false
        }
        let age = Date().timeIntervalSince(absentAt)
        return age >= 0 && age < legacySummaryRecordsAbsenceTTL
    }

    nonisolated private static func setLegacySummaryRecordsKnownAbsent(_ absent: Bool) {
        if absent {
            UserDefaults.standard.set(Date(), forKey: legacySummaryRecordsAbsentAtKey)
        } else {
            UserDefaults.standard.removeObject(forKey: legacySummaryRecordsAbsentAtKey)
        }
    }

    private func legacySummarySyncRecords() async throws -> [CKRecord] {
        let query = CKQuery(recordType: CloudKitSummaryRecord.recordType, predicate: NSPredicate(value: true))
        var records: [CKRecord] = []

        do {
            var page = try await cloudTransport.records(
                matching: query,
                inZoneWith: nil,
                desiredKeys: nil,
                resultsLimit: CKQueryOperation.maximumResults
            )
            while true {
                // CloudKit can return successful matches and per-record failures in
                // the same page. A partial page cannot establish account absence.
                records.append(contentsOf: try page.recordsOrThrow())

                guard let cursor = page.queryCursor else { break }
                page = try await cloudTransport.records(
                    continuingMatchFrom: cursor,
                    desiredKeys: nil,
                    resultsLimit: CKQueryOperation.maximumResults
                )
            }
        } catch {
            Self.setLegacySummaryRecordsKnownAbsent(false)
            AppLog.shared.iCloudSync("Could not scan legacy summary sync records: \(error.localizedDescription)", level: .error)
            throw error
        }

        Self.setLegacySummaryRecordsKnownAbsent(records.isEmpty)
        if records.isEmpty {
            AppLog.shared.iCloudSync(
                "No legacy summary records in this account; skipping that scan briefly",
                level: .debug
            )
        }

        return records
    }

    private func backupRecordBelongsToRecording(_ record: CKRecord, recordingId: UUID) -> Bool {
        guard let recordingIdValue = record[Self.fieldRecordingId] as? String,
              let recordRecordingId = UUID(uuidString: recordingIdValue) else {
            return false
        }
        return recordRecordingId == recordingId
    }

    private func deletionMarkerRecordName(kind: CloudDeletionTargetKind, id: UUID) -> String {
        let prefix: String
        switch kind {
        case .recording:
            prefix = Self.backupDeletionRecordPrefix
        case .transcript:
            prefix = Self.backupTranscriptDeletionRecordPrefix
        case .summary:
            prefix = Self.backupSummaryDeletionRecordPrefix
        case .importedAudio:
            prefix = Self.backupImportedAudioDeletionRecordPrefix
        }
        return makeBackupRecordName(prefix: prefix, id: id)
    }

    private func decodeDeletionTarget(record: CKRecord) -> CloudDeletionTarget? {
        decodeDeletionTarget(
            recordName: record.recordID.recordName,
            recordingId: (record[Self.fieldRecordingId] as? String).flatMap { UUID(uuidString: $0) },
            deletedAt: record[Self.fieldDeletedAt] as? Date ?? Date.distantPast
        )
    }

    private func decodeDeletionTarget(
        recordName: String,
        recordingId: UUID?,
        deletedAt: Date
    ) -> CloudDeletionTarget? {
        if let id = decodeBackupRecordUUID(
            recordName: recordName,
            prefix: Self.backupTranscriptDeletionRecordPrefix
        ) {
            return CloudDeletionTarget(
                kind: .transcript,
                id: id,
                recordingId: recordingId,
                deletedAt: deletedAt
            )
        }
        if let id = decodeBackupRecordUUID(
            recordName: recordName,
            prefix: Self.backupSummaryDeletionRecordPrefix
        ) {
            return CloudDeletionTarget(
                kind: .summary,
                id: id,
                recordingId: recordingId,
                deletedAt: deletedAt
            )
        }

        // Must be decoded before the recording fallback below. An imported-audio
        // marker carries `recordingId`, so falling through would read it as a
        // whole-recording tombstone and delete the recording and its summary on
        // every other device — the opposite of what the user asked for.
        if let id = decodeBackupRecordUUID(
            recordName: recordName,
            prefix: Self.backupImportedAudioDeletionRecordPrefix
        ) {
            return CloudDeletionTarget(
                kind: .importedAudio,
                id: id,
                recordingId: id,
                deletedAt: deletedAt
            )
        }

        let recordingTarget = recordingId ?? decodeBackupRecordUUID(
            recordName: recordName,
            prefix: Self.backupDeletionRecordPrefix
        )
        guard let recordingTarget else { return nil }
        return CloudDeletionTarget(
            kind: .recording,
            id: recordingTarget,
            recordingId: nil,
            deletedAt: deletedAt
        )
    }

#if DEBUG
    func deletionMarkerRecordNameForTesting(kind: CloudDeletionTargetKind, id: UUID) -> String {
        deletionMarkerRecordName(kind: kind, id: id)
    }

    func decodeDeletionTargetForTesting(
        recordName: String,
        recordingId: UUID? = nil,
        deletedAt: Date = Date()
    ) -> CloudDeletionTarget? {
        decodeDeletionTarget(
            recordName: recordName,
            recordingId: recordingId,
            deletedAt: deletedAt
        )
    }
#endif

    private func makeBackupRecordName(prefix: String, id: UUID) -> String {
        return "\(prefix)\(id.uuidString)"
    }

    private func decodeBackupRecordUUID(recordName: String, prefix: String) -> UUID? {
        guard recordName.hasPrefix(prefix) else { return nil }
        let uuidText = String(recordName.dropFirst(prefix.count))
        return UUID(uuidString: uuidText)
    }

    /// Takes a recording the user deleted mid-run back out of this run's plan.
    ///
    /// The planning pass counted it and put it in the manifest delta before the
    /// write loops began. Leaving the addition in would let the manifest claim a
    /// record this run never wrote — for a recording being uploaded for the first
    /// time, one that does not exist in the cloud at all.
    private func dropDeletedRecordingFromRun(
        _ recordID: CKRecord.ID,
        manifestDelta: inout ManifestDelta,
        result: inout CloudBackupResult
    ) {
        manifestDelta.addRecordings.remove(recordID.recordName)
        result.recordingsBackedUp = max(0, result.recordingsBackedUp - 1)
        AppLog.shared.iCloudSync(
            "A recording was deleted while this run was in flight; leaving it to the deletion flow",
            level: .debug
        )
    }

    /// Whether a managed object is still part of its context.
    ///
    /// The write loops await inside each iteration to stage audio, so the user can
    /// delete a recording between one entry and the next. A deleted object is a
    /// fault whose fields read back as nil or zero, and applying those to its
    /// cloud record would overwrite good data with blanks. An entry that fails
    /// this is dropped from the run and left to the deletion flow, which
    /// tombstones it on this pass or the next.
    static func isLiveManagedObject(_ object: NSManagedObject) -> Bool {
        object.managedObjectContext != nil && !object.isDeleted
    }

    /// Room left on the volume holding the staging directory, or `nil` when it
    /// will not say. `forImportantUsage` is the figure that accounts for what the
    /// system would purge on demand, which is what a copy this size can rely on.
    private func availableStagingCapacity() -> Int64? {
        let values = try? FileManager.default.temporaryDirectory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        )
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private func audioFileSignature(for url: URL) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? Int64) ?? 0
        let modifiedTime = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)-\(Int64(modifiedTime))"
    }

    /// The backup state signature for rows already read on the main context.
    ///
    /// Copying the values is all that stays on the main actor; the hash — a byte
    /// walk over every transcript and summary body — and the audio file stats run
    /// on a background task.
    private func computeBackupStateSignature(
        recordings: [RecordingEntry],
        transcripts: [TranscriptEntry],
        summaries: [SummaryEntry],
        options: CloudBackupOptions
    ) async -> String {
        let input = Self.backupSignatureInput(
            recordings: recordings,
            transcripts: transcripts,
            summaries: summaries,
            options: options,
            settings: options.includeSettings
                ? collectSettingsForBackup(includeSensitiveSettings: options.includeSensitiveSettings)
                : nil,
            documentsURL: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        )
        return await Task.detached(priority: .utility) {
            Self.backupStateSignature(for: input)
        }.value
    }

    /// Everything a backup state signature covers, copied out of Core Data so it
    /// can be hashed off the main actor.
    struct BackupSignatureInput: Sendable {
        struct Recording: Sendable {
            var tokens: [String]
            /// Where the audio may be, in `CoreDataManager.getAbsoluteURL` order.
            /// Empty unless audio is part of the backup.
            var audioCandidatePaths: [String]
        }

        struct Setting: Sendable {
            var key: String
            var value: Data
        }

        var header: [String]
        var recordings: [Recording]
        var transcripts: [[String]]
        var summaries: [[String]]
        /// nil when settings are not backed up.
        var settings: (sensitiveToken: String, values: [Setting])?
    }

    /// Copies the signature's values out of managed objects. Call on the queue of
    /// the context that owns the rows.
    nonisolated static func backupSignatureInput(
        recordings: [RecordingEntry],
        transcripts: [TranscriptEntry],
        summaries: [SummaryEntry],
        options: CloudBackupOptions,
        settings: (values: [String: Data], includedSensitiveSettings: Bool)?,
        documentsURL: URL?
    ) -> BackupSignatureInput {
        func dateToken(_ date: Date?) -> String {
            guard let date else { return "-" }
            return String(Int64(date.timeIntervalSince1970 * 1000))
        }

        let header = [
            "v3",
            options.includeAudioFiles ? "audio:on" : "audio:off",
            options.includeSettings ? "settings:on" : "settings:off",
            options.includeSensitiveSettings ? "sensitive:on" : "sensitive:off"
        ]

        let recordingInputs = recordings
            .sorted { ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "") }
            .map { recording -> BackupSignatureInput.Recording in
                let tokens = [
                    recording.id?.uuidString ?? "-",
                    recording.recordingName ?? "-",
                    recording.recordingURL ?? "-",
                    dateToken(recording.recordingDate),
                    dateToken(recording.createdAt),
                    dateToken(recording.lastModified),
                    String(recording.fileSize),
                    String(recording.duration),
                    recording.audioQuality ?? "-",
                    recording.transcriptionStatus ?? "-",
                    recording.summaryStatus ?? "-",
                    recording.transcriptId?.uuidString ?? "-",
                    recording.summaryId?.uuidString ?? "-",
                    String(recording.locationLatitude),
                    String(recording.locationLongitude),
                    String(recording.locationAccuracy),
                    dateToken(recording.locationTimestamp),
                    recording.locationAddress ?? "-"
                ]
                var audioCandidatePaths: [String] = []
                if options.includeAudioFiles,
                   let storedURL = recording.recordingURL,
                   let documentsURL {
                    audioCandidatePaths = CoreDataManager
                        .storedURLCandidates(storedURL, documentsURL: documentsURL)
                        .map(\.path)
                }
                return BackupSignatureInput.Recording(tokens: tokens, audioCandidatePaths: audioCandidatePaths)
            }

        let transcriptInputs = transcripts
            .sorted { ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "") }
            .map { transcript in
                [
                    transcript.id?.uuidString ?? "-",
                    transcript.recordingId?.uuidString ?? "-",
                    transcript.engine ?? "-",
                    dateToken(transcript.createdAt),
                    dateToken(transcript.lastModified),
                    String(transcript.processingTime),
                    String(transcript.confidence),
                    transcript.segments ?? "-",
                    transcript.speakerMappings ?? "-",
                    transcript.selectedRepresentation ?? "-"
                ]
            }

        let summaryInputs = summaries
            .sorted { ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "") }
            .map { summary in
                [
                    summary.id?.uuidString ?? "-",
                    summary.recordingId?.uuidString ?? "-",
                    summary.transcriptId?.uuidString ?? "-",
                    summary.summary ?? "-",
                    summary.tasks ?? "-",
                    summary.reminders ?? "-",
                    summary.titles ?? "-",
                    summary.contentType ?? "-",
                    summary.aiMethod ?? "-",
                    dateToken(summary.generatedAt),
                    String(summary.version),
                    String(summary.wordCount),
                    String(summary.originalLength),
                    String(summary.compressionRatio),
                    String(summary.confidence),
                    String(summary.processingTime)
                ]
            }

        let settingsInput = settings.map { settings in
            (
                sensitiveToken: settings.includedSensitiveSettings ? "settings-sensitive:yes" : "settings-sensitive:no",
                values: settings.values.keys.sorted().compactMap { key in
                    settings.values[key].map { BackupSignatureInput.Setting(key: key, value: $0) }
                }
            )
        }

        return BackupSignatureInput(
            header: header,
            recordings: recordingInputs,
            transcripts: transcriptInputs,
            summaries: summaryInputs,
            settings: settingsInput
        )
    }

    /// Hashes a signature input. Pure apart from the audio file stats, and safe on
    /// any thread. Produces the same digest the main-actor version always did, so
    /// stored signatures stay valid across the change.
    nonisolated static func backupStateSignature(for input: BackupSignatureInput) -> String {
        var hashBuilder = StableHashBuilder()
        input.header.forEach { hashBuilder.combine($0) }

        let fileManager = FileManager.default
        for recording in input.recordings {
            recording.tokens.forEach { hashBuilder.combine($0) }
            // Same resolution as `getAbsoluteURL`: the first candidate that exists.
            if let path = recording.audioCandidatePaths.first(where: { fileManager.fileExists(atPath: $0) }) {
                let attributes = try? fileManager.attributesOfItem(atPath: path)
                let size = (attributes?[.size] as? Int64) ?? 0
                let modifiedTime = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                hashBuilder.combine((path as NSString).lastPathComponent)
                hashBuilder.combine("\(size)-\(Int64(modifiedTime))")
            }
        }
        for transcript in input.transcripts {
            transcript.forEach { hashBuilder.combine($0) }
        }
        for summary in input.summaries {
            summary.forEach { hashBuilder.combine($0) }
        }
        if let settings = input.settings {
            hashBuilder.combine(settings.sensitiveToken)
            for setting in settings.values {
                hashBuilder.combine(setting.key)
                hashBuilder.combine(setting.value)
            }
        }
        return hashBuilder.hexDigest
    }

    private func backupRecordBelongsToExcludedRecording(
        _ record: CKRecord,
        excludedRecordingIds: Set<UUID>
    ) -> Bool {
        guard let recordingIdValue = record[Self.fieldRecordingId] as? String,
              let recordingId = UUID(uuidString: recordingIdValue) else {
            return false
        }
        return excludedRecordingIds.contains(recordingId)
    }

    private func dateToken(_ date: Date?) -> String {
        guard let date else { return "-" }
        return String(Int64(date.timeIntervalSince1970 * 1000))
    }

    private func ensureBackupIdentifiers(
        recordings: [RecordingEntry],
        transcripts: [TranscriptEntry],
        summaries: [SummaryEntry]
    ) throws -> BackupIdentifierFixupResult {
        var result = BackupIdentifierFixupResult()
        var contextsToSave: [NSManagedObjectContext] = []

        func trackContext(_ context: NSManagedObjectContext?) {
            guard let context else { return }
            if !contextsToSave.contains(where: { $0 === context }) {
                contextsToSave.append(context)
            }
        }

        for recording in recordings where recording.id == nil {
            recording.id = UUID()
            result.recordingsAssigned += 1
            trackContext(recording.managedObjectContext)
        }

        for transcript in transcripts where transcript.id == nil {
            transcript.id = UUID()
            result.transcriptsAssigned += 1
            trackContext(transcript.managedObjectContext)
        }

        for summary in summaries where summary.id == nil {
            summary.id = UUID()
            result.summariesAssigned += 1
            trackContext(summary.managedObjectContext)
        }

        if result.totalAssigned > 0 {
            for context in contextsToSave where context.hasChanges {
                try context.save()
            }
        }

        return result
    }

    private struct StableHashBuilder {
        private var hash: UInt64 = 1469598103934665603
        private static let prime: UInt64 = 1099511628211

        mutating func combine(_ text: String) {
            combine(Data(text.utf8))
        }

        mutating func combine(_ data: Data) {
            for byte in data {
                hash ^= UInt64(byte)
                hash = hash &* Self.prime
            }
            // Field separator to avoid accidental concatenation collisions.
            hash ^= 0x1F
            hash = hash &* Self.prime
        }

        var hexDigest: String {
            String(format: "%016llx", hash)
        }
    }

    private func updateStringField(
        _ key: String,
        value: String?,
        on record: CKRecord,
        changed: inout Bool
    ) {
        let current = record[key] as? String
        if current != value {
            record[key] = value as CKRecordValue?
            changed = true
        }
    }

    private func clearRecordField(
        _ key: String,
        on record: CKRecord,
        changed: inout Bool
    ) {
        guard record[key] != nil else { return }
        record[key] = nil
        changed = true
    }

    private func clearAudioBackupFields(on record: CKRecord, changed: inout Bool) {
        clearRecordField(Self.fieldAudioAsset, on: record, changed: &changed)
        clearRecordField(Self.fieldAudioFileName, on: record, changed: &changed)
        clearRecordField(Self.fieldAudioByteCount, on: record, changed: &changed)
        clearRecordField(Self.fieldAudioSignature, on: record, changed: &changed)
    }

    private func clearImportedAudioFields(on record: CKRecord, changed: inout Bool) {
        clearRecordField(Self.fieldRecordingURL, on: record, changed: &changed)
        clearAudioBackupFields(on: record, changed: &changed)
    }

    private func hasAudioBackupFields(_ record: CKRecord) -> Bool {
        record[Self.fieldAudioAsset] != nil ||
            record[Self.fieldAudioFileName] != nil ||
            record[Self.fieldAudioByteCount] != nil ||
            record[Self.fieldAudioSignature] != nil
    }

    private func updateDateField(
        _ key: String,
        value: Date?,
        on record: CKRecord,
        changed: inout Bool
    ) {
        let current = record[key] as? Date
        if current != value {
            record[key] = value as CKRecordValue?
            changed = true
        }
    }

    private func updateIntField(
        _ key: String,
        value: Int,
        on record: CKRecord,
        changed: inout Bool
    ) {
        let current = intValue(from: record[key], defaultValue: Int.min)
        if current != value {
            record[key] = NSNumber(value: value)
            changed = true
        }
    }

    private func updateInt64Field(
        _ key: String,
        value: Int64,
        on record: CKRecord,
        changed: inout Bool
    ) {
        let current = int64Value(from: record[key], defaultValue: Int64.min)
        if current != value {
            record[key] = NSNumber(value: value)
            changed = true
        }
    }

    private func updateDoubleField(
        _ key: String,
        value: Double,
        on record: CKRecord,
        changed: inout Bool
    ) {
        let current = doubleValue(from: record[key], defaultValue: Double.nan)
        if current.isNaN || abs(current - value) > 0.0000001 {
            record[key] = NSNumber(value: value)
            changed = true
        }
    }

    /// Stamps lifecycle state on a record that is being written anyway.
    ///
    /// `syncUpdatedAt` and the device identifier are only touched when something
    /// else about the record changed. Writing them unconditionally made every
    /// record dirty on every device: A would upload, B would see a different device
    /// identifier and upload it back, and the two would trade the same 161 records
    /// forever.
    private func markBackupRecordActive(_ record: CKRecord, changed: inout Bool) {
        var lifecycleChanged = false
        updateStringField(Self.fieldSyncLifecycle, value: Self.syncLifecycleActive, on: record, changed: &lifecycleChanged)
        updateIntField(Self.fieldSyncSchemaVersion, value: Self.activeManifestSchemaVersion, on: record, changed: &lifecycleChanged)

        guard changed || lifecycleChanged else { return }

        record[Self.fieldSyncUpdatedAt] = syncClock.now
        record[Self.fieldDeviceIdentifier] = deviceIdentifier
        changed = true
    }

    private func isActiveBackupRecord(_ record: CKRecord) -> Bool {
        let lifecycle = record[Self.fieldSyncLifecycle] as? String
        let schemaVersion = intValue(from: record[Self.fieldSyncSchemaVersion])
        return lifecycle == Self.syncLifecycleActive && schemaVersion >= Self.activeManifestSchemaVersion
    }

    private func isTrustedManifestRecord(_ record: CKRecord) -> Bool {
        intValue(from: record[Self.fieldManifestSchemaVersion]) >= Self.activeManifestSchemaVersion
    }

    private var activeManifestMigrationCompleted: Bool {
        get { UserDefaults.standard.bool(forKey: Self.activeManifestMigrationCompletedKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.activeManifestMigrationCompletedKey) }
    }

    private var quarantinedBackupRecordNames: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.quarantinedBackupRecordNamesKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: Self.quarantinedBackupRecordNamesKey) }
    }

    private var quarantinedLegacySummaryRecordNames: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.quarantinedLegacySummaryRecordNamesKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: Self.quarantinedLegacySummaryRecordNamesKey) }
    }

    private func removeQuarantineEntries(backupRecordNames: [String], legacySummaryRecordNames: [String]) {
        if !backupRecordNames.isEmpty {
            quarantinedBackupRecordNames.subtract(backupRecordNames)
        }
        if !legacySummaryRecordNames.isEmpty {
            quarantinedLegacySummaryRecordNames.subtract(legacySummaryRecordNames)
        }
    }

    private func intValue(from rawValue: Any?, defaultValue: Int = 0) -> Int {
        if let value = rawValue as? Int {
            return value
        }
        if let value = rawValue as? Int64 {
            return Int(value)
        }
        if let value = rawValue as? NSNumber {
            return value.intValue
        }
        return defaultValue
    }

    private func int64Value(from rawValue: Any?, defaultValue: Int64 = 0) -> Int64 {
        if let value = rawValue as? Int64 {
            return value
        }
        if let value = rawValue as? Int {
            return Int64(value)
        }
        if let value = rawValue as? NSNumber {
            return value.int64Value
        }
        return defaultValue
    }

    private func doubleValue(from rawValue: Any?, defaultValue: Double = 0) -> Double {
        if let value = rawValue as? Double {
            return value
        }
        if let value = rawValue as? NSNumber {
            return value.doubleValue
        }
        return defaultValue
    }

    // MARK: - Batched CloudKit I/O
    //
    // Every fetch, save, and delete below runs through `CloudKitBatchExecutor`.
    // Routine sync must never walk a collection one record at a time: 161 metadata
    // records cost minutes that way, and every extra request was another chance to
    // meet a 503 or a rate limit.

    private func validateiCloudAccountAvailability() async throws {
        let accountStatus = try await cloudTransport.accountStatus()
        guard accountStatus == .available else {
            throw NSError(
                domain: "iCloudStorageManager",
                code: 4003,
                userInfo: [NSLocalizedDescriptionKey: "iCloud account is not available."]
            )
        }
    }

    private func fetchOrCreateRecord(
        recordType: String,
        recordID: CKRecord.ID
    ) async throws -> CKRecord {
        let outcome = try await cloudExecutor.fetch([recordID])
        recordMetrics(fetch: outcome)
        try outcome.throwIfIncomplete()

        if let existingRecord = outcome.records[recordID], existingRecord.recordType == recordType {
            return existingRecord
        }
        return CKRecord(recordType: recordType, recordID: recordID)
    }

    /// The routine read path: the manifest names every live record, so the whole
    /// dataset arrives in `ceil(count / 100)` requests. Records the manifest names
    /// but CloudKit no longer holds are simply absent from the result.
    private func fetchBackupRecordsByRecordNames(
        _ recordNames: [String],
        expectedRecordTypes: Set<String>,
        desiredKeys: [CKRecord.FieldKey]? = nil
    ) async throws -> [CKRecord] {
        guard !recordNames.isEmpty else { return [] }

        let outcome = try await cloudExecutor.fetch(
            recordNames.map { CKRecord.ID(recordName: $0) },
            desiredKeys: desiredKeys
        )
        recordMetrics(fetch: outcome)
        try outcome.throwIfIncomplete()

        return recordNames.compactMap { recordName in
            guard let record = outcome.records[CKRecord.ID(recordName: recordName)] else { return nil }
            return expectedRecordTypes.contains(record.recordType) ? record : nil
        }
    }

    private func fetchBackupRecordsByRecordNames(
        _ recordNames: [String],
        expectedRecordType: String,
        desiredKeys: [CKRecord.FieldKey]? = nil
    ) async throws -> [CKRecord] {
        guard !recordNames.isEmpty else { return [] }

        let outcome = try await cloudExecutor.fetch(
            recordNames.map { CKRecord.ID(recordName: $0) },
            desiredKeys: desiredKeys
        )
        recordMetrics(fetch: outcome)
        try outcome.throwIfIncomplete()

        return recordNames.compactMap { recordName in
            guard let record = outcome.records[CKRecord.ID(recordName: recordName)] else { return nil }
            return record.recordType == expectedRecordType ? record : nil
        }
    }

    /// Full type scan.
    ///
    /// Reserved for first install, a missing or untrusted manifest, explicit
    /// recovery, and schema diagnostics. Routine sync uses the manifest instead —
    /// a query walks every record in the zone and is what made an ordinary
    /// activation cost a full enumeration.
    private func fetchBackupRecords(
        recordType: String,
        desiredKeys: [CKRecord.FieldKey]? = nil
    ) async throws -> [CKRecord] {
        // A server-requested backoff covers queries too. Starting a scan during one
        // is exactly the traffic CloudKit asked us to stop sending — and returning
        // an empty list would let the caller read the backoff as an empty cloud.
        if let deferredUntil = cloudExecutor.deferredUntil {
            AppLog.shared.iCloudSync(
                "Skipped a \(recordType) scan: CloudKit asked for a backoff " +
                "for another \(Int(deferredUntil.timeIntervalSinceNow))s",
                level: .debug
            )
            throw CloudSyncDeferredError(until: deferredUntil, recordCount: 0)
        }

        // The query and the records it returns fail in different ways, and they are
        // not interchangeable: a query that could not run at all may be a schema
        // problem worth a fallback, while a record CloudKit could not return is a
        // hole in the dataset that no fallback fixes and none of them should hide.
        let scan: QueryScanResult
        do {
            scan = try await runQueryScan(recordType: recordType, desiredKeys: desiredKeys)
        } catch let error as CKError {
            // A query does not run through the batch executor, so the retry policy
            // never sees this error. Falling straight into a zone scan would put
            // another request on the wire inside a backoff the server just asked
            // for; the fallback exists for schema problems, not for throttling.
            if let deferredUntil = cloudExecutor.recordDeferralIfThrottled(error) {
                AppLog.shared.iCloudSync(
                    "CloudKit throttled a \(recordType) scan; waiting " +
                    "\(Int(deferredUntil.timeIntervalSinceNow))s instead of falling back to a zone scan",
                    level: .debug
                )
                throw CloudSyncDeferredError(until: deferredUntil, recordCount: 0)
            }
            return try await recordsFromZoneChangesIfSupported(recordType: recordType, otherwise: error)
        } catch {
            return try await recordsFromZoneChangesIfSupported(recordType: recordType, otherwise: error)
        }

        if let failure = scan.failures.first {
            // A scan is the only way a cloud-only record is ever found: the
            // manifest path only looks up ids it already knows. Reporting a
            // partial page as a complete dataset loses that record for good.
            AppLog.shared.iCloudSync(
                "A \(recordType) scan could not read \(scan.failures.count) record(s); " +
                "reporting the scan as incomplete rather than as a smaller dataset",
                level: .error
            )
            throw failure.error
        }

        if !scan.records.isEmpty {
            return scan.records
        }

        let zoneQueryRecords = try await fetchBackupRecordsInDefaultZoneQuery(
            recordType: recordType,
            desiredKeys: desiredKeys
        )
        if !zoneQueryRecords.isEmpty {
            return zoneQueryRecords
        }

        // An empty query result is the normal answer for a type with no records —
        // for example a device that has never had anything deleted asking for
        // deletion markers. Treat a zone that cannot enumerate changes as "nothing
        // more to try" rather than failing the sync around it.
        let zoneChangeRecords = try await recordsFromZoneChangesIfSupported(
            recordType: recordType,
            otherwise: nil
        )
        if !zoneChangeRecords.isEmpty {
            return zoneChangeRecords
        }

        return []
    }

    /// Change enumeration exists only in custom zones, and this app's records all
    /// live in the default one, so CloudKit rejects the call outright there. That
    /// rejection means "this listing method is unavailable", not "the sync failed":
    /// it yields no records, and any error that sent us here is rethrown instead.
    private func recordsFromZoneChangesIfSupported(
        recordType: String,
        otherwise originalError: (any Error)?
    ) async throws -> [CKRecord] {
        do {
            return try await fetchBackupRecordsUsingZoneChanges(recordType: recordType)
        } catch let error as CKError where error.isUnsupportedZoneChangeRequest {
            AppLog.shared.iCloudSync(
                "The default zone does not support change enumeration; " +
                "treating the \(recordType) query result as final",
                level: .debug
            )
            if let originalError {
                throw Self.actionableScanError(originalError, recordType: recordType)
            }
            return []
        }
    }

    /// Neither way of listing a record type works when the query has no index and
    /// the default zone cannot enumerate changes. Say which one is missing and how
    /// to add it, rather than passing CloudKit's own wording to the user.
    private static func actionableScanError(_ error: any Error, recordType: String) -> any Error {
        guard isMissingQueryableIndexDiagnostic(error.localizedDescription) else {
            return error
        }
        return cloudBackupQueryableIndexError(recordType: recordType)
    }

    private struct QueryScanResult {
        var records: [CKRecord] = []
        var failures: [(recordID: CKRecord.ID, error: any Error)] = []
    }

    /// Walks every page of a type query, keeping the records and the per-record
    /// failures apart so the caller can tell a smaller dataset from an incomplete read.
    private func runQueryScan(
        recordType: String,
        desiredKeys: [CKRecord.FieldKey]?
    ) async throws -> QueryScanResult {
        let query = CKQuery(recordType: recordType, predicate: NSPredicate(value: true))
        var scan = QueryScanResult()
        var page = try await cloudTransport.records(
            matching: query,
            inZoneWith: nil,
            desiredKeys: desiredKeys,
            resultsLimit: CKQueryOperation.maximumResults
        )

        while true {
            scan.records.append(contentsOf: page.records)
            scan.failures.append(contentsOf: page.failures)

            guard let queryCursor = page.queryCursor else {
                break
            }
            page = try await cloudTransport.records(
                continuingMatchFrom: queryCursor,
                desiredKeys: desiredKeys,
                resultsLimit: CKQueryOperation.maximumResults
            )
        }

        return scan
    }

    private func fetchBackupRecordsInDefaultZoneQuery(
        recordType: String,
        desiredKeys: [CKRecord.FieldKey]?
    ) async throws -> [CKRecord] {
        let query = CKQuery(recordType: recordType, predicate: NSPredicate(value: true))
        let page = try await cloudTransport.records(
            matching: query,
            inZoneWith: CKRecordZone.default().zoneID,
            desiredKeys: desiredKeys,
            resultsLimit: 1000
        )
        return try await CloudQueryPagination.collect(
            firstPage: (try page.recordsOrThrow(), page.queryCursor)
        ) { cursor in
            let next = try await cloudTransport.records(
                continuingMatchFrom: cursor, desiredKeys: desiredKeys, resultsLimit: 1000
            )
            return (try next.recordsOrThrow(), next.queryCursor)
        }
    }

    private func fetchBackupRecordsUsingZoneChanges(recordType: String) async throws -> [CKRecord] {
        let records = try await cloudTransport.recordZoneChanges(inZoneWith: CKRecordZone.default().zoneID)
        return records.filter { $0.recordType == recordType }
    }

    /// Answers "is there anything of ours in this CloudKit environment?" from the
    /// manifest plus a single record, instead of downloading every indexed record.
    private func cloudHasAnyContentBackupRecord() async throws -> Bool {
        let manifest = try await fetchTrustedActiveManifestRecordNames()
        guard let probeRecordName = manifest.allRecordNames.first else {
            // No trusted manifest is not proof the cloud is empty, but it is proof
            // this device cannot skip its upload: seeding again is safe and cheap
            // compared with a full scan on every activation.
            return false
        }

        let probeID = CKRecord.ID(recordName: probeRecordName)
        let outcome = try await cloudExecutor.fetch([probeID])
        recordMetrics(fetch: outcome)
        try outcome.throwIfIncomplete()
        return outcome.records[probeID] != nil
    }

    private func hasAtLeastOneBackupRecord(recordType: String) async throws -> Bool {
        let query = CKQuery(recordType: recordType, predicate: NSPredicate(value: true))
        do {
            let page = try await cloudTransport.records(
                matching: query,
                inZoneWith: CKRecordZone.default().zoneID,
                desiredKeys: nil,
                resultsLimit: 1
            )
            return !page.records.isEmpty
        } catch {
            // Fallback for accounts/environments where this query variant is unavailable.
            let records = try await fetchBackupRecords(recordType: recordType)
            return !records.isEmpty
        }
    }

    // MARK: - Manifest

    private func fetchTrustedActiveManifestRecordNames() async throws -> CloudActiveManifest {
        try await contentIndexCoordinator.fetchTrustedManifest()
    }

    /// Adds and removes manifest entries without overwriting what another device
    /// wrote. See `CloudContentIndexCoordinator` for why a whole-record rewrite of
    /// `content_index` is never acceptable outside repair.
    /// - Returns: the manifest CloudKit settled on, which is not always this
    ///   delta applied to the snapshot: a concurrent write is conflict-rebased by
    ///   the coordinator, so another device's addition or removal comes back here.
    ///   `nil` when there was nothing to send.
    @discardableResult
    private func applyManifestDelta(_ delta: ManifestDelta) async throws -> CloudActiveManifest? {
        guard !delta.isEmpty else { return nil }
        return try await contentIndexCoordinator.apply(delta)
    }

    /// Full manifest replacement. Explicit repair and one-time migration only.
    private func replaceBackupContentIndex(with manifest: CloudActiveManifest) async throws {
        _ = try await contentIndexCoordinator.replace(with: manifest)
    }

    private func fetchBackupRecordsFromContentIndex(
        desiredKeys: [CKRecord.FieldKey]? = nil
    ) async throws -> BackupContentRecordsFromIndex {
        let state = try await contentIndexCoordinator.fetchManifestState()
        let manifest = state.manifest
        // An untrusted manifest and a trusted empty one are different answers, and
        // the caller decides what to do about each — so both come back labelled
        // rather than as one indistinguishable empty result.
        guard state.isTrusted, !manifest.isEmpty else {
            return BackupContentRecordsFromIndex(isTrusted: state.isTrusted)
        }

        return BackupContentRecordsFromIndex(
            manifest: manifest,
            isTrusted: true,
            recordings: try await fetchBackupRecordsByRecordNames(
                Array(manifest.recordings).sorted(),
                expectedRecordType: Self.backupRecordingRecordType,
                desiredKeys: desiredKeys
            ),
            transcripts: try await fetchBackupRecordsByRecordNames(
                Array(manifest.transcripts).sorted(),
                expectedRecordType: Self.backupTranscriptRecordType,
                desiredKeys: desiredKeys
            ),
            summaries: try await fetchBackupRecordsByRecordNames(
                Array(manifest.summaries).sorted(),
                expectedRecordType: Self.backupSummaryRecordType,
                desiredKeys: desiredKeys
            )
        )
    }

    private func removeBackupRecordNamesFromContentIndex(
        recordingRecordNames: [String],
        transcriptRecordNames: [String],
        summaryRecordNames: [String]
    ) async throws {
        try await applyManifestDelta(
            .removing(
                recordings: Set(recordingRecordNames),
                transcripts: Set(transcriptRecordNames),
                summaries: Set(summaryRecordNames)
            )
        )
    }

    // MARK: - Multi-Device Arbitration
    //
    // Two devices can hold different versions of the same item. Both sync legs
    // consult the item's *content* timestamp — never `syncUpdatedAt`, which is
    // rewritten on every save and would make the cloud copy look permanently
    // newer — so the newest edit wins regardless of which device syncs last.
    //
    // Both rules deliberately fall back to the previous "local wins on upload,
    // cloud wins on restore" behaviour when either side has no usable timestamp:
    // an unknown age must never block an item from syncing.

    static let recordingContentTimestampKeys = [fieldLastModified, fieldCreatedAt, fieldRecordingDate]
    static let transcriptContentTimestampKeys = [fieldLastModified, fieldCreatedAt]
    static let summaryContentTimestampKeys = [fieldLastModified, fieldGeneratedAt, fieldCreatedAt]

    /// A local edit is only treated as beating a delete from another device when it
    /// lands more than this far after the deletion. Absorbs cross-device clock skew
    /// and the common race where a delete and a background write happen together.
    static let deletionReviveGraceInterval: TimeInterval = 60

    /// How long a deletion marker is kept in CloudKit once its work is done.
    ///
    /// A marker exists so devices that were not present for a delete still learn
    /// about it. Nothing ever removed them, so every delete the user had made was
    /// replayed on every sync: sixty-six markers against a hundred and fifty live
    /// records read ten thousand records and took six minutes. Past this window a
    /// marker whose target is already gone from this device is retired. A device
    /// that has been offline longer than this re-uploads what it still holds, which
    /// is the same trade every tombstone-collecting sync engine makes.
    static let deletionMarkerRetentionInterval: TimeInterval = 30 * 24 * 60 * 60

    /// Posted when the network comes back and durable work is still queued.
    static let networkRestoredNotification = Notification.Name("iCloudNetworkRestored")

    /// Whether a cloud recording carries nothing this device could keep.
    ///
    /// `CoreDataManager.cleanupOrphanedRecordings` deletes any local recording with
    /// no audio, no transcript and no summary — deliberately without a tombstone,
    /// because a tombstone would take a good recording and its audio down on every
    /// device. Restore applied no equivalent test, so a cloud recording in that
    /// shape was recreated on every pass and deleted again by the next launch's
    /// cleanup: a loop with no exit. It also changed the local dataset on every
    /// launch, which kept `localDataDiffersFromLastBackup` permanently true and
    /// stopped the maintenance throttle from ever suppressing a routine sync.
    ///
    /// Deliberately narrow, and it must stay that way. A metadata-only cloud
    /// recording is *not* enough on its own: a restore run with `includeAudioFiles`
    /// off produces exactly that, and discovering those records is its own tested
    /// requirement. Three things have to be absent together before this device
    /// declines to materialize the row:
    ///
    /// - no `recordingURL`, so the record does not even name audio elsewhere,
    /// - no audio backup fields, so there is no asset in the cloud to fetch later,
    /// - no transcript and no summary record for it in this run's snapshot.
    ///
    /// Keyed on the transcript and summary *records* rather than the recording's own
    /// `transcriptId`/`summaryId` fields, because those are what
    /// `cleanupOrphanedRecordings` effectively tests: an id pointing at a record that
    /// no longer exists is precisely the shape that kept regenerating the orphan.
    ///
    /// Skipping is never destructive: the cloud record is left untouched, so a pass
    /// working from a partial snapshot simply restores it on a later, complete one.
    static func cloudRecordingHasNothingToRestore(
        _ record: CKRecord,
        recordingId: UUID,
        transcriptRecordingIds: Set<UUID>,
        summaryRecordingIds: Set<UUID>
    ) -> Bool {
        if transcriptRecordingIds.contains(recordingId) || summaryRecordingIds.contains(recordingId) {
            return false
        }
        if let url = record[fieldRecordingURL] as? String, !url.isEmpty {
            return false
        }
        return !cloudRecordingNamesAudio(record)
    }

    /// Whether a recording record names audio, judged from metadata alone.
    /// Recording records are fetched without `audioAsset` on the routine path, so
    /// this must never depend on the asset being present. An empty string or a zero
    /// count is a cleared field, not audio — treating it as audio would leave the
    /// restore/cleanup loop running.
    private static func cloudRecordingNamesAudio(_ record: CKRecord) -> Bool {
        if let signature = record[fieldAudioSignature] as? String, !signature.isEmpty {
            return true
        }
        if let fileName = record[fieldAudioFileName] as? String, !fileName.isEmpty {
            return true
        }
        if let byteCount = record[fieldAudioByteCount] as? Int64, byteCount > 0 {
            return true
        }
        if let byteCount = record[fieldAudioByteCount] as? Int, byteCount > 0 {
            return true
        }
        return record[fieldAudioAsset] != nil
    }

    /// True when this device should write its version over the cloud record.
    static func shouldUploadLocalVersion(localTimestamp: Date?, cloudTimestamp: Date?) -> Bool {
        guard let localTimestamp, let cloudTimestamp else { return true }
        return localTimestamp >= cloudTimestamp
    }

    /// True when a cloud record should overwrite the matching local row.
    static func shouldApplyCloudVersion(cloudTimestamp: Date?, localTimestamp: Date?) -> Bool {
        guard let cloudTimestamp, let localTimestamp else { return true }
        return cloudTimestamp >= localTimestamp
    }

    /// The timestamp a restored summary row takes from its cloud record.
    ///
    /// It has to be the one the two legs compare — `lastModified` first — and not
    /// `generatedAt` on its own. `SummaryEntry` has a single timestamp, so a cloud
    /// record whose `lastModified` is later than its `generatedAt` (an older build
    /// or another client wrote them apart) restored a row that was still older
    /// than the cloud copy: the backup leg declined to upload it and the restore
    /// leg wrote the same stale value again, on every sync, forever. Taking the
    /// compared value makes the row agree with the cloud after one pass.
    static func restoredSummaryTimestamp(cloudContentTimestamp: Date?, cloudGeneratedAt: Date?) -> Date? {
        cloudContentTimestamp ?? cloudGeneratedAt
    }

    /// True when a local item changed after another device deleted it, so the later
    /// edit wins and the tombstone should be withdrawn instead of applied.
    static func shouldReviveLocallyModifiedItem(localTimestamp: Date?, deletedAt: Date) -> Bool {
        // Without both timestamps there is no proof the local edit came after the
        // delete, and a tombstone must never be withdrawn on a guess. `distantPast`
        // is the sentinel `decodeDeletionTarget` uses for a marker with no time.
        guard let localTimestamp, deletedAt > .distantPast else { return false }
        return localTimestamp > deletedAt.addingTimeInterval(deletionReviveGraceInterval)
    }

    /// A tombstone records when the user actually deleted the item, not when the
    /// marker reached CloudKit. If two devices report the same deletion, the earliest
    /// claim wins so a late-arriving marker cannot erase newer work elsewhere.
    static func resolvedDeletionTimestamp(existing: Date?, requested: Date) -> Date {
        guard let existing else { return requested }
        return min(existing, requested)
    }

    /// The content timestamp of a cloud backup record, or nil when it carries none.
    private func backupRecordContentTimestamp(_ record: CKRecord, keys: [String]) -> Date? {
        for key in keys {
            if let value = record[key] as? Date {
                return value
            }
        }
        return nil
    }

    private func localRecordingContentTimestamp(_ recording: RecordingEntry) -> Date? {
        recording.lastModified ?? recording.createdAt ?? recording.recordingDate
    }

    private func localTranscriptContentTimestamp(_ transcript: TranscriptEntry) -> Date? {
        transcript.lastModified ?? transcript.createdAt
    }

    /// SummaryEntry has no `lastModified` of its own, so the backup writes this
    /// same value into both `generatedAt` and `lastModified` on the cloud record
    /// and the two dedupe rules line up. The one asymmetry is deliberate: where
    /// this returns nil the upload substitutes `Date()`, so a summary carrying
    /// neither timestamp sorts oldest locally but newest in the cloud for a
    /// single pass. The restore leg then writes that stamp back into the row and
    /// the two agree from the next cycle on.
    private func localSummaryContentTimestamp(_ summary: SummaryEntry) -> Date? {
        summary.generatedAt ?? summary.recording?.recordingDate
    }

    /// Attaches the recording's audio to its backup record when the stored signature
    /// does not match the file on disk. Returns true when a new asset was attached.
    /// Attaches the recording's audio when the file on disk differs from what the
    /// cloud record already holds.
    ///
    /// The asset is always built from an immutable staging copy: a recording that is
    /// still being written, or that the user deletes mid-upload, would otherwise
    /// fail the whole batch with `.assetFileModified`. A missing source skips the
    /// asset and keeps the metadata — audio must never be able to block metadata.
    private func attachAudioBackupIfNeeded(
        recording: RecordingEntry,
        to record: CKRecord,
        appCoordinator: AppDataCoordinator,
        staging: any CloudAssetStaging,
        includeAudioFiles: Bool,
        recorder: CloudSyncRunRecorder?,
        stagingByteBudget: Int64,
        availableStagingCapacity: Int64?,
        stagedBytes: inout Int64,
        result: inout CloudBackupResult,
        changed: inout Bool
    ) async -> Bool {
        // Read before the staging copy suspends. The user can delete this
        // recording while the copy runs, and a deleted managed object reports
        // zero — which would be recorded as this file's duration.
        let durationSeconds = recording.duration
        let localURL = appCoordinator.getAbsoluteURL(for: recording)
        var sourceExists = false
        var signature: String?
        var byteCount: Int64 = 0
        if let localURL, FileManager.default.fileExists(atPath: localURL.path) {
            sourceExists = true
            signature = audioFileSignature(for: localURL)
            byteCount = (try? FileManager.default.attributesOfItem(atPath: localURL.path))?[.size] as? Int64 ?? 0
        }

        let decision = CloudAudioAssetPolicy.decide(
            includeAudioFiles: includeAudioFiles,
            sourceExists: sourceExists,
            localSignature: signature,
            cloudSignature: record[Self.fieldAudioSignature] as? String,
            byteCount: byteCount,
            stagedBytesSoFar: stagedBytes,
            stagingByteBudget: stagingByteBudget,
            availableCapacity: availableStagingCapacity
        )

        switch decision {
        case .skippedUnchanged:
            result.audioFilesSkippedUnchanged += 1
            return false
        case .skippedDisabled, .skippedMissingSource:
            return false
        case .deferredOverStagingBudget:
            // The audio is owed, not skipped: the signature is left alone, so the
            // next run offers this file again rather than taking the
            // nothing-changed shortcut past it.
            result.audioFilesPendingRetry += 1
            return false
        case .deferredInsufficientSpace(let requiredBytes, let availableBytes):
            result.audioFilesPendingRetry += 1
            result.audioFilesDeferredForInsufficientSpace += 1
            reportStagingCapacityShortage(
                for: recording,
                signature: signature,
                requiredBytes: requiredBytes,
                availableBytes: availableBytes
            )
            return false
        case .upload(let uploadByteCount, let uploadSignature):
            guard let localURL, let stagedURL = await staging.stage(localURL) else {
                // Either the file went away between the check and the copy, or the
                // copy itself failed — a full or momentarily unwritable temporary
                // directory. Metadata still uploads, but this run has not done what
                // it set out to do: its signature already covers this file's
                // unchanged contents, so stamping it would let every later run take
                // the nothing-changed shortcut and never come back for the audio.
                result.audioFilesPendingRetry += 1
                return false
            }

            stagedBytes += uploadByteCount
            record[Self.fieldAudioAsset] = CKAsset(fileURL: stagedURL)
            changed = true
            updateStringField(Self.fieldAudioFileName, value: localURL.lastPathComponent, on: record, changed: &changed)
            updateInt64Field(Self.fieldAudioByteCount, value: uploadByteCount, on: record, changed: &changed)
            updateStringField(Self.fieldAudioSignature, value: uploadSignature, on: record, changed: &changed)
            recorder?.addAudio(fileCount: 1, byteCount: uploadByteCount, seconds: durationSeconds)
            return true
        }
    }

    private func reportStagingCapacityShortage(
        for recording: RecordingEntry,
        signature: String?,
        requiredBytes: Int64,
        availableBytes: Int64
    ) {
        guard let signature else { return }
        let identity = recording.id?.uuidString ?? recording.recordingName ?? "recording"
        let key = "\(identity):\(signature)"
        guard reportedStagingCapacityShortages.insert(key).inserted else { return }

        publishMaintenanceMessage(
            "Audio backup for \(recording.recordingName ?? "this recording") is waiting for disk space " +
                "(needs \(requiredBytes) bytes; \(availableBytes) available)."
        )
    }

    /// Brings the audio assets down for records that are about to be written to
    /// disk. The snapshot deliberately arrives without them.
    /// Whether a cloud recording's audio has to be brought down to this device.
    ///
    /// Only when it is not here already: no local file, or one whose size differs
    /// from the size the cloud record states. Asking only "does the cloud record
    /// have audio" refetched every backed-up asset on every sync, and the restore
    /// loop then copied each one over the identical local file — gigabytes of
    /// downloads and disk writes a day for a library that had not changed. A cloud
    /// record with no stated size (an older backup) cannot show a difference, so
    /// existing local audio is kept.
    nonisolated static func cloudAudioNeedsDownload(
        localAudioByteCount: Int64?,
        cloudAudioByteCount: Int64?
    ) -> Bool {
        guard let localAudioByteCount else { return true }
        guard let cloudAudioByteCount, cloudAudioByteCount > 0 else { return false }
        return localAudioByteCount != cloudAudioByteCount
    }

    private static func cloudAudioByteCount(_ record: CKRecord) -> Int64? {
        if let byteCount = record[fieldAudioByteCount] as? Int64 { return byteCount }
        if let byteCount = record[fieldAudioByteCount] as? Int { return Int64(byteCount) }
        return nil
    }

    /// The size of a recording's audio file on this device, or nil when there is
    /// no file.
    private func localAudioByteCount(
        for recording: RecordingEntry,
        appCoordinator: AppDataCoordinator,
        fileManager: FileManager
    ) -> Int64? {
        guard let url = appCoordinator.coreDataManager.getAbsoluteURL(for: recording),
              let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }

    private func localAudioByteCountsByRecordingId(
        appCoordinator: AppDataCoordinator,
        fileManager: FileManager
    ) throws -> [UUID: Int64] {
        var byteCounts: [UUID: Int64] = [:]
        for recording in try appCoordinator.coreDataManager.getAllRecordings() {
            guard let id = recording.id,
                  let byteCount = localAudioByteCount(
                      for: recording, appCoordinator: appCoordinator, fileManager: fileManager
                  ) else { continue }
            byteCounts[id] = byteCount
        }
        return byteCounts
    }

    private func recordingRecordsWithAudioAssets(
        _ records: [CKRecord],
        localAudioByteCounts: [UUID: Int64]
    ) async throws -> [CKRecord] {
        // Requiring `audioSignature` skipped older backups: they carry an asset
        // but predate that field, so a bootstrap scan — which omits `audioAsset`
        // — handed them to the restore loop with no asset at all and they were
        // silently restored as metadata-only entries. Any record whose audio
        // metadata says an asset should be there is refetched.
        let recordsMissingAssets = records.filter { record in
            guard record[Self.fieldAudioAsset] == nil, hasAudioBackupFields(record) else { return false }
            let recordingId = decodeBackupRecordUUID(
                recordName: record.recordID.recordName,
                prefix: Self.backupRecordingRecordPrefix
            )
            return Self.cloudAudioNeedsDownload(
                localAudioByteCount: recordingId.flatMap { localAudioByteCounts[$0] },
                cloudAudioByteCount: Self.cloudAudioByteCount(record)
            )
        }
        guard !recordsMissingAssets.isEmpty else { return records }

        let outcome = try await cloudExecutor.fetch(recordsMissingAssets.map(\.recordID))
        recordMetrics(fetch: outcome)
        try outcome.throwIfIncomplete()

        // A record the server reports as gone was deleted by another device between
        // the metadata snapshot and this read. Falling back to the stale copy would
        // write a recording back to this device that the confirming read has just
        // said no longer exists. Records this fetch never asked about are untouched.
        return records.compactMap { record in
            if let refreshed = outcome.records[record.recordID] { return refreshed }
            return outcome.missing.contains(record.recordID) ? nil : record
        }
    }
    /// Local counterpart of `resolveLatestRecordsPerRecording`: picks the one row per
    /// recording that every device will agree on, and reports the rows it supersedes.
    ///
    /// The two rules must stay in step — newest timestamp wins, ties broken on the
    /// identifier — because the cloud copy is deduplicated by one and the local rows
    /// by the other. If they disagree, devices trade uploads and deletions forever.
    /// Rows with no recording are never grouped, so they are always kept.
    nonisolated static func latestPerRecording<Item>(
        _ items: [Item],
        recordingId: (Item) -> UUID?,
        timestamp: (Item) -> Date?,
        identifier: (Item) -> UUID?
    ) -> (kept: [Item], superseded: [Item]) {
        var winnersByRecordingId: [UUID: Item] = [:]
        var kept: [Item] = []
        var superseded: [Item] = []

        func isNewer(_ candidate: Item, than current: Item) -> Bool {
            let candidateTimestamp = timestamp(candidate) ?? .distantPast
            let currentTimestamp = timestamp(current) ?? .distantPast
            if candidateTimestamp != currentTimestamp {
                return candidateTimestamp > currentTimestamp
            }
            // Same tie-breaker as the cloud rule, whose record names are the identifier
            // behind a shared prefix.
            return (identifier(candidate)?.uuidString ?? "") > (identifier(current)?.uuidString ?? "")
        }

        for item in items {
            guard let groupId = recordingId(item) else {
                kept.append(item)
                continue
            }

            if let currentWinner = winnersByRecordingId[groupId] {
                if isNewer(item, than: currentWinner) {
                    superseded.append(currentWinner)
                    winnersByRecordingId[groupId] = item
                } else {
                    superseded.append(item)
                }
            } else {
                winnersByRecordingId[groupId] = item
            }
        }

        return (kept + Array(winnersByRecordingId.values), superseded)
    }

    private func resolveLatestRecordsPerRecording(
        _ records: [CKRecord],
        recordingIdField: String,
        timestampKeys: [String]
    ) -> LatestPerRecordingResolution {
        var winnersByRecordingId: [UUID: CKRecord] = [:]
        var recordsWithoutRecordingId: [CKRecord] = []
        var loserRecordIDs: [CKRecord.ID] = []

        for record in records {
            guard let recordingIdValue = record[recordingIdField] as? String,
                  let recordingId = UUID(uuidString: recordingIdValue) else {
                recordsWithoutRecordingId.append(record)
                continue
            }

            if let currentWinner = winnersByRecordingId[recordingId] {
                if isBackupRecord(record, newerThan: currentWinner, timestampKeys: timestampKeys) {
                    loserRecordIDs.append(currentWinner.recordID)
                    winnersByRecordingId[recordingId] = record
                } else {
                    loserRecordIDs.append(record.recordID)
                }
            } else {
                winnersByRecordingId[recordingId] = record
            }
        }

        return LatestPerRecordingResolution(
            keptRecords: Array(winnersByRecordingId.values) + recordsWithoutRecordingId,
            loserRecordIDs: loserRecordIDs
        )
    }

    private func isBackupRecord(
        _ candidate: CKRecord,
        newerThan current: CKRecord,
        timestampKeys: [String]
    ) -> Bool {
        Self.isBackupRecordNewer(
            candidateTimestamp: backupRecordTimestamp(candidate, keys: timestampKeys),
            currentTimestamp: backupRecordTimestamp(current, keys: timestampKeys),
            candidateRecordName: candidate.recordID.recordName,
            currentRecordName: current.recordID.recordName
        )
    }

    /// What to do with a `SelectedAIEngine` value arriving from a settings backup.
    enum RestoredEngineSelection: Equatable {
        case accept
        case replace(String)
        case reject
    }

    /// Decides the fate of a restored engine selection.
    ///
    /// Rejecting the key whenever the backup came from the other platform drops
    /// selections that are perfectly valid on both — Mistral, Gemini, Compatible
    /// API, Apple Native — so support is judged per engine instead. Removed
    /// providers are mapped where a successor exists: an OpenAI selection is
    /// restored as Compatible API, which is where startup already migrates the
    /// matching credentials, rather than being discarded alongside them.
    static func resolveRestoredEngineSelection(_ selectedEngine: String) -> RestoredEngineSelection {
        if LegacyLlamaMigration.isLegacyEngineIdentifier(selectedEngine) {
            return .reject
        }

        // The removed cloud provider whose configuration survives under a new name.
        if selectedEngine.caseInsensitiveCompare("OpenAI") == .orderedSame {
            return .replace(AIEngineType.openAICompatible.rawValue)
        }

        guard let engine = AIEngineType(rawValue: selectedEngine) else {
            // AWS Bedrock and anything else this build no longer knows about.
            return .reject
        }

        return engine.isSupportedOnCurrentPlatform ? .accept : .reject
    }

    /// Whether a restored row should become the one the recording points at.
    /// Shared by the transcript and summary restore legs.
    ///
    /// The restore leg matches cloud rows to local rows by id, so a row
    /// carrying a *different* id has no local counterpart to arbitrate against and
    /// would otherwise be linked unconditionally. That is the delete-and-retranscribe
    /// (or delete-and-regenerate-summary) case: one device replaced its child row,
    /// another still holds the old backup, and relinking would point the recording
    /// at the older content and strand the newer row for the duplicate prune to collect.
    ///
    /// Same id always relinks — it is the row already in place. Otherwise the newer
    /// content timestamp wins, and an unknown timestamp on either side defers to the
    /// existing link rather than guessing.
    static func shouldRelinkRestoredRow(
        candidateId: UUID,
        candidateTimestamp: Date?,
        linkedId: UUID?,
        linkedTimestamp: Date?
    ) -> Bool {
        guard let linkedId, linkedId != candidateId else { return true }
        guard let candidateTimestamp, let linkedTimestamp else { return false }
        return candidateTimestamp > linkedTimestamp
    }

    /// The cloud half of the "one row per recording" rule, kept separate from the
    /// CKRecord plumbing so it can be tested directly against its local counterpart
    /// in `latestPerRecording`. The two must pick the same winner from the same
    /// facts, or devices trade uploads and deletions forever.
    ///
    /// Record names are the row identifier behind a per-type constant prefix, so
    /// ordering them is equivalent to ordering the identifiers themselves.
    static func isBackupRecordNewer(
        candidateTimestamp: Date,
        currentTimestamp: Date,
        candidateRecordName: String,
        currentRecordName: String
    ) -> Bool {
        if candidateTimestamp != currentTimestamp {
            return candidateTimestamp > currentTimestamp
        }

        // Deterministic tie-breaker for equal timestamps.
        return candidateRecordName > currentRecordName
    }

    private func backupRecordTimestamp(_ record: CKRecord, keys: [String]) -> Date {
        for key in keys {
            if let value = record[key] as? Date {
                return value
            }
        }
        return Date.distantPast
    }

    private func deleteBackupRecords(_ recordIDs: [CKRecord.ID]) async throws {
        guard !recordIDs.isEmpty else { return }
        let outcome = try await cloudExecutor.delete(recordIDs)
        recordMetrics(modify: outcome)
        try outcome.throwIfIncomplete()
    }

    private func deleteBackupRecord(_ recordID: CKRecord.ID) async throws {
        try await deleteBackupRecords([recordID])
    }

    private func saveBackupRecord(_ record: CKRecord) async throws {
        try await saveBackupRecords([record])
    }

    /// Saves a collection in batches and resolves `.serverRecordChanged` per record.
    ///
    /// Only the records that conflicted are sent again — a batch is never replayed
    /// because one item in it lost a race. The conflict itself is decided by the
    /// same newest-content-wins rule the backup leg uses, so a server copy that is
    /// newer than ours is a successful skip rather than an overwrite.
    /// - Returns: what CloudKit holds for these records afterwards — the copies
    ///   this device wrote, plus the server's copy wherever it turned out to be
    ///   newer than ours. The caller folds that into the run's snapshot, so the
    ///   restore leg applies a winning remote edit in the same pass instead of
    ///   carrying our stale local copy forward.
    struct BackupSaveOutcome {
        /// What CloudKit holds for these records afterwards — the copies this
        /// device wrote, plus the server's wherever it turned out to be newer.
        var settledRecords: [CKRecord] = []
        /// True when audio CloudKit refused was stripped so the metadata could go.
        /// The run must not then record itself as fully uploaded, or the signature
        /// shortcut would skip the retry that was promised.
        var didDropAudioToSaveMetadata = false
    }

    @discardableResult
    private func saveBackupRecords(
        _ records: [CKRecord],
        validate: (@MainActor () throws -> Void)? = nil
    ) async throws -> BackupSaveOutcome {
        try validate?()
        guard !records.isEmpty else { return BackupSaveOutcome() }

        var pending = records
        var settled: [CKRecord.ID: CKRecord] = [:]
        var droppedAudio = false
        var attempt = 0

        while !pending.isEmpty {
            let outcome = try await cloudExecutor.save(pending, validate: validate)
            recordMetrics(modify: outcome)

            for (recordID, savedRecord) in outcome.saved {
                settled[recordID] = savedRecord
            }

            // An unreadable or changed audio file must not take the recording's
            // metadata — or every other record in the batch — down with it. Strip
            // the asset and send the metadata on its own; clearing the stored
            // signature leaves the audio to be retried on a later run.
            var recordsToRetryWithoutAudio: [CKRecord] = []
            let recordsByID = Dictionary(uniqueKeysWithValues: pending.map { ($0.recordID, $0) })
            for (recordID, failure) in outcome.failures {
                guard let ckError = failure as? CKError, ckError.isAssetFileProblem,
                      let record = recordsByID[recordID] else { continue }
                record[Self.fieldAudioAsset] = nil
                record[Self.fieldAudioSignature] = nil
                recordsToRetryWithoutAudio.append(record)
                droppedAudio = true
                AppLog.shared.iCloudSync(
                    "CloudKit could not take the audio for a recording; " +
                    "uploading its metadata without it and retrying the audio later",
                    level: .error
                )
            }

            let remainingFailures = outcome.failures.filter { recordID, failure in
                guard let ckError = failure as? CKError else { return true }
                return !(ckError.isAssetFileProblem && recordsByID[recordID] != nil)
            }

            if let failure = remainingFailures.values.first {
                if let ckError = failure as? CKError,
                   let recordType = pending.first?.recordType,
                   let schemaError = cloudBackupProductionSchemaError(from: ckError, recordType: recordType) {
                    AppLog.shared.iCloudSync(schemaError.localizedDescription, level: .error)
                    throw schemaError
                }
                AppLog.shared.iCloudSync(
                    "CloudKit save failed: \(failure.localizedDescription)",
                    level: .error
                )
                throw failure
            }

            // A deferred save reached nobody. Returning here would let the caller
            // record the upload as done and skip it on the next activation.
            //
            // Checked directly rather than through `throwIfIncomplete()`, which
            // reads the unfiltered failure set and would rethrow the very asset
            // errors just handled above.
            if let deferredUntil = outcome.deferredUntil, !outcome.deferred.isEmpty {
                throw CloudSyncDeferredError(until: deferredUntil, recordCount: outcome.deferred.count)
            }

            guard !outcome.conflicts.isEmpty || !recordsToRetryWithoutAudio.isEmpty else {
                return BackupSaveOutcome(
                    settledRecords: Array(settled.values),
                    didDropAudioToSaveMetadata: droppedAudio
                )
            }

            attempt += 1
            guard attempt <= maxRetryAttempts else {
                // These records are still unsent. Returning the ones that settled
                // would let the run commit its manifest and backup signature, and a
                // matching signature would then skip the unsent edit forever.
                AppLog.shared.iCloudSync(
                    "Gave up rebasing \(outcome.conflicts.count) record(s) another device kept changing",
                    level: .error
                )
                throw CloudSyncUnsettledRecordsError(recordCount: outcome.conflicts.count)
            }

            var retryRecords: [CKRecord] = recordsToRetryWithoutAudio
            for (recordID, serverRecord) in outcome.conflicts {
                guard let localRecord = recordsByID[recordID] else { continue }
                if let rebased = resolveSaveConflict(local: localRecord, server: serverRecord) {
                    retryRecords.append(rebased)
                } else {
                    // The server's copy won. It, not our unsent local record, is
                    // what the cloud holds for this id.
                    settled[recordID] = serverRecord
                }
            }
            pending = retryRecords
        }

        return BackupSaveOutcome(
            settledRecords: Array(settled.values),
            didDropAudioToSaveMetadata: droppedAudio
        )
    }

    /// Rebases one conflicted save onto the server's current record.
    /// Returns `nil` when the server's copy wins and nothing should be sent.
    private func resolveSaveConflict(local: CKRecord, server: CKRecord) -> CKRecord? {
        if local.recordType == Self.backupDeletionRecordType {
            // A deletion marker records when the user deleted, not when the marker
            // reached CloudKit, so the earliest claim survives a conflict.
            let requested = local[Self.fieldDeletedAt] as? Date ?? Date()
            let resolved = Self.resolvedDeletionTimestamp(
                existing: server[Self.fieldDeletedAt] as? Date,
                requested: requested
            )
            mergeBackupRecordFields(from: local, into: server)
            server[Self.fieldDeletedAt] = resolved
            return server
        }

        guard let timestampKeys = Self.contentTimestampKeys(for: local.recordType) else {
            mergeBackupRecordFields(from: local, into: server)
            return server
        }

        let localTimestamp = backupRecordContentTimestamp(local, keys: timestampKeys)
        let serverTimestamp = backupRecordContentTimestamp(server, keys: timestampKeys)
        guard Self.shouldUploadLocalVersion(
            localTimestamp: localTimestamp,
            cloudTimestamp: serverTimestamp
        ) else {
            // Another device holds a newer edit. Leaving it alone is the correct
            // outcome, not a failure — the restore leg brings it down.
            AppLog.shared.iCloudSync(
                "Kept a newer iCloud version of \(local.recordType) during save",
                level: .debug
            )
            return nil
        }

        mergeBackupRecordFields(from: local, into: server)
        return server
    }

    private static func contentTimestampKeys(for recordType: String) -> [String]? {
        switch recordType {
        case backupRecordingRecordType:
            return recordingContentTimestampKeys
        case backupTranscriptRecordType:
            return transcriptContentTimestampKeys
        case backupSummaryRecordType:
            return summaryContentTimestampKeys
        default:
            return nil
        }
    }

    static func backupSourceSelection(from coreDataManager: CoreDataManager) throws -> CloudBackupSourceSelection {
        backupSourceSelection(
            allRecordings: try coreDataManager.getAllRecordings(),
            allTranscripts: try coreDataManager.getAllTranscripts(),
            allSummaries: try coreDataManager.getAllSummaries()
        )
    }

    /// The selection rules over rows already fetched, from any context. Call on
    /// that context's queue.
    nonisolated static func backupSourceSelection(
        allRecordings: [RecordingEntry],
        allTranscripts: [TranscriptEntry],
        allSummaries: [SummaryEntry]
    ) -> CloudBackupSourceSelection {
        let excludedRecordingIds = Set(allRecordings.compactMap { recording in
            recording.isCloudSyncDisabled ? recording.id : nil
        })
        let recordings = allRecordings.filter { recording in
            guard let recordingId = recording.id else { return true }
            return !excludedRecordingIds.contains(recordingId)
        }
        let syncableTranscripts = allTranscripts.filter { transcript in
            guard let recordingId = transcript.recordingId else { return true }
            return !excludedRecordingIds.contains(recordingId)
        }
        let syncableSummaries = allSummaries.filter { summary in
            let recordingId = summary.recordingId ?? summary.recording?.id
            guard let recordingId else { return true }
            return !excludedRecordingIds.contains(recordingId)
        }

        // Only the current row per recording is worth uploading. Sending older
        // duplicates too meant the cloud-side dedupe deleted them again on every
        // pass, so each sync re-uploaded and re-deleted the same records.
        let transcripts = latestPerRecording(
            syncableTranscripts,
            recordingId: { $0.recordingId ?? $0.recording?.id },
            timestamp: { $0.lastModified ?? $0.createdAt },
            identifier: { $0.id }
        )
        let summaries = latestPerRecording(
            syncableSummaries,
            recordingId: { $0.recordingId ?? $0.recording?.id },
            timestamp: { $0.generatedAt ?? $0.recording?.recordingDate },
            identifier: { $0.id }
        )

        return CloudBackupSourceSelection(
            recordings: recordings,
            transcripts: transcripts.kept,
            summaries: summaries.kept,
            excludedRecordingIds: excludedRecordingIds,
            supersededTranscripts: transcripts.superseded,
            supersededSummaries: summaries.superseded
        )
    }

    /// Drops local transcript/summary rows that a newer row for the same recording has
    /// superseded, so two devices that each created their own copy converge instead of
    /// trading uploads. Only rows the recording no longer points at are removed, and no
    /// iCloud deletion markers are written — see `deleteSupersededDuplicates`.
    func pruneSupersededLocalDuplicates(
        appCoordinator: AppDataCoordinator
    ) throws -> (transcripts: Int, summaries: Int) {
        let selection = try Self.backupSourceSelection(from: appCoordinator.coreDataManager)
        guard !selection.supersededTranscripts.isEmpty || !selection.supersededSummaries.isEmpty else {
            return (0, 0)
        }

        return try appCoordinator.coreDataManager.deleteSupersededDuplicates(
            transcriptIds: selection.supersededTranscripts.compactMap(\.id),
            summaryIds: selection.supersededSummaries.compactMap(\.id)
        )
    }

    private func cloudBackupProductionSchemaError(from error: CKError, recordType: String) -> NSError? {
        let diagnosticText = "\(error.localizedDescription) \(String(describing: error))".lowercased()
        let isMissingTypeInProduction = Self.isMissingProductionSchemaDiagnostic(diagnosticText)

        guard isMissingTypeInProduction else {
            return nil
        }

        return Self.cloudBackupProductionSchemaError(recordType: recordType)
    }

    static func isMissingProductionSchemaDiagnostic(_ diagnosticText: String) -> Bool {
        let normalized = diagnosticText.lowercased()
        return normalized.contains("cannot create new type") &&
            normalized.contains("production schema")
    }

    /// CloudKit refuses a fetch-everything query unless the record type carries a
    /// QUERYABLE index on `recordName`. Saving records creates the type but never
    /// the index, so a container can hold data that cannot be listed.
    static func isMissingQueryableIndexDiagnostic(_ diagnosticText: String) -> Bool {
        let normalized = diagnosticText.lowercased()
        return normalized.contains("not queryable") || normalized.contains("not marked queryable")
    }

    static let missingQueryableIndexErrorCode = 4013

    /// A record type that was never created in this container. Querying it is not
    /// a failure — there is simply nothing of that type here.
    static func isAbsentRecordTypeDiagnostic(_ error: CKError) -> Bool {
        if error.code == .unknownItem { return true }
        let normalized = error.localizedDescription.lowercased()
        return normalized.contains("did not find record type") ||
            normalized.contains("unknown record type") ||
            normalized.contains("record type") && normalized.contains("not found")
    }

    /// Names the one thing that fixes this, because the raw CloudKit string does
    /// not: the index has to be added per record type in the CloudKit Console.
    static func cloudBackupQueryableIndexError(recordType: String) -> NSError {
        NSError(
            domain: "iCloudStorageManager",
            code: missingQueryableIndexErrorCode,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "iCloud sync cannot list \(recordType) records because that record type has no " +
                    "queryable index on recordName.",
                NSLocalizedRecoverySuggestionErrorKey:
                    "In the CloudKit Console, open Schema › Indexes for \(recordType) and add a " +
                    "QUERYABLE index on recordName, then deploy the schema to production. " +
                    "Deletions made on other devices cannot be seen until this exists."
            ]
        )
    }

    static func cloudBackupProductionSchemaError(recordType: String) -> NSError {
        NSError(
            domain: "iCloudStorageManager",
            code: Self.missingProductionSchemaErrorCode,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "iCloud sync needs a CloudKit production schema update before this build can save \(recordType). " +
                    "Deploy the development CloudKit schema for \(Self.sharedContainerIdentifier) to production, then try syncing again."
            ]
        )
    }

    private func mergeBackupRecordFields(from source: CKRecord, into destination: CKRecord) {
        for key in source.allKeys() {
            destination[key] = source[key]
        }
    }

    private func isRecordAlreadyExistsConflict(_ error: CKError) -> Bool {
        if error.code == .serverRecordChanged {
            return true
        }

        if error.localizedDescription.lowercased().contains("already exists") {
            return true
        }

        if let partialErrors = error.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
            for nestedError in partialErrors.values {
                if let nestedCKError = nestedError as? CKError {
                    if isRecordAlreadyExistsConflict(nestedCKError) {
                        return true
                    }
                } else if nestedError.localizedDescription.lowercased().contains("already exists") {
                    return true
                }
            }
        }

        return false
    }

    private func backupSettingsToiCloud(
        includeSensitiveSettings: Bool
    ) async throws -> (backedUp: Bool, includedSensitiveSettings: Bool) {
        let settingsValues = collectSettingsForBackup(includeSensitiveSettings: includeSensitiveSettings)
        guard !settingsValues.values.isEmpty else {
            return (false, false)
        }

        let payload = CodableSettingsBackupPayload(
            createdAt: Date(),
            includesSensitiveValues: settingsValues.includedSensitiveSettings,
            sourcePlatform: Self.currentSettingsPlatform,
            values: settingsValues.values
        )
        let payloadData = try JSONEncoder().encode(payload)

        let recordID = CKRecord.ID(recordName: Self.backupSettingsRecordName)
        let record = try await fetchOrCreateRecord(
            recordType: Self.backupSettingsRecordType,
            recordID: recordID)

        // A quiet device used to upload this record on every routine pass, because
        // the payload carries `createdAt` and the record carries `settingsUpdatedAt`
        // — both stamped fresh each run, so nothing ever looked equal. That was the
        // whole of a permanent `saved=1`, and it is indistinguishable in the metrics
        // from a device genuinely sending an edit.
        let existingPayload = (record[Self.fieldSettingsPayload] as? Data)
            .flatMap { try? JSONDecoder().decode(CodableSettingsBackupPayload.self, from: $0) }
        if intValue(from: record[Self.fieldSettingsSchemaVersion]) == Self.backupSchemaVersion,
           Self.settingsBackupIsUnchanged(
               existingValues: existingPayload?.values,
               existingIncludesSensitiveValues: existingPayload?.includesSensitiveValues,
               values: settingsValues.values,
               includesSensitiveValues: settingsValues.includedSensitiveSettings
           ) {
            return (true, settingsValues.includedSensitiveSettings)
        }

        record[Self.fieldSettingsPayload] = payloadData
        record[Self.fieldSettingsIncludesSensitive] = payload.includesSensitiveValues
        record[Self.fieldSettingsSchemaVersion] = Self.backupSchemaVersion
        record[Self.fieldSettingsUpdatedAt] = Date()
        record[Self.fieldDeviceIdentifier] = deviceIdentifier

        try await saveBackupRecord(record)
        return (true, payload.includesSensitiveValues)
    }

    /// Whether the cloud already holds exactly these settings.
    ///
    /// Compares the settings themselves and nothing else. `createdAt` and
    /// `sourcePlatform` are deliberately excluded: the first changes on every run,
    /// and the second would make two devices with identical settings overwrite each
    /// other forever just for having different platforms.
    /// Takes the decoded fields rather than the payload type, which is file-private,
    /// so the rule stays a pure function the tests can drive.
    static func settingsBackupIsUnchanged(
        existingValues: [String: Data]?,
        existingIncludesSensitiveValues: Bool?,
        values: [String: Data],
        includesSensitiveValues: Bool
    ) -> Bool {
        guard let existingValues, let existingIncludesSensitiveValues else { return false }
        return existingIncludesSensitiveValues == includesSensitiveValues
            && existingValues == values
    }

    private func restoreSettingsFromiCloud() async throws -> (restored: Bool, includedSensitiveSettings: Bool) {
        let recordID = CKRecord.ID(recordName: Self.backupSettingsRecordName)

        do {
            let outcome = try await cloudExecutor.fetch([recordID])
            recordMetrics(fetch: outcome)
            try outcome.throwIfIncomplete()
            guard let record = outcome.records[recordID] else {
                return (false, false)
            }
            guard let rawPayloadData = record[Self.fieldSettingsPayload] as? Data else {
                return (false, false)
            }

            let includesSensitive = record[Self.fieldSettingsIncludesSensitive] as? Bool ?? false

            let payload = try JSONDecoder().decode(CodableSettingsBackupPayload.self, from: rawPayloadData)
            applySettingsPayload(payload)
            return (true, includesSensitive)
        } catch let error as CKError where error.code == .unknownItem {
            return (false, false)
        }
    }

    private func collectSettingsForBackup(includeSensitiveSettings: Bool) -> (values: [String: Data], includedSensitiveSettings: Bool) {
        var encodedValues: [String: Data] = [:]
        var includedSensitive = false
        let defaults = UserDefaults.standard

        for key in Self.backedUpSettingsKeys {
            guard let rawValue = defaults.object(forKey: key) else { continue }

            let sensitive = isSensitiveSettingKey(key)
            if sensitive && !includeSensitiveSettings {
                continue
            }

            guard let encoded = try? PropertyListSerialization.data(
                fromPropertyList: rawValue,
                format: .binary,
                options: 0
            ) else {
                continue
            }

            encodedValues[key] = encoded
            if sensitive {
                includedSensitive = true
            }
        }

        return (encodedValues, includedSensitive)
    }

    private func applySettingsPayload(_ payload: CodableSettingsBackupPayload) {
        let defaults = UserDefaults.standard

        for (key, encodedValue) in payload.values {
            guard shouldApplySettingsKey(
                key,
                encodedValue: encodedValue,
                sourcePlatform: payload.sourcePlatform
            ) else {
                AppLog.shared.iCloudSync(
                    "Skipped platform-specific setting '\(key)' from \(payload.sourcePlatform ?? "legacy") backup",
                    level: .debug
                )
                continue
            }

            if KeychainSecretStore.isLegacyAWSSettingKey(key) {
                // Never restore settings from the removed AWS provider. This
                // also handles backups created before AWS settings were removed
                // from backedUpSettingsKeys.
                defaults.removeObject(forKey: key)
                continue
            }

            guard let rawValue = try? PropertyListSerialization.propertyList(
                from: encodedValue,
                options: [],
                format: nil
            ) else {
                continue
            }

            if applyLegacySensitiveSetting(rawValue, forKey: key) {
                defaults.removeObject(forKey: key)
                continue
            }

            guard let restoredValue = restoredValue(forKey: key, rawValue: rawValue) else {
                continue
            }

            defaults.set(restoredValue, forKey: key)
        }

        defaults.synchronize()
    }

    /// Adjusts a backed-up value for the device it is being restored onto.
    /// Returns nil to skip the key entirely.
    private func restoredValue(forKey key: String, rawValue: Any) -> Any? {
        if key == "SelectedAIEngine", let selectedEngine = rawValue as? String {
            switch Self.resolveRestoredEngineSelection(selectedEngine) {
            case .accept:
                return rawValue
            case .replace(let replacement):
                AppLog.shared.iCloudSync(
                    "Restored engine selection '\(selectedEngine)' as '\(replacement)'",
                    level: .debug
                )
                return replacement
            case .reject:
                AppLog.shared.iCloudSync(
                    "Skipped restoring unsupported engine selection '\(selectedEngine)'",
                    level: .debug
                )
                return nil
            }
        }

        guard key == MLXSwiftSettingsKeys.modelId else {
            return rawValue
        }

        // A model id is only meaningful relative to device RAM and platform.
        // Restoring an 8GB device's 9B selection onto a 4GB device — or a Mac
        // backup's 27B onto an iPhone, where it is not even in the catalog —
        // would strand the engine on a model it can never load.
        guard let requestedModelId = rawValue as? String else {
            return rawValue
        }

        return MLXSwiftSettingsKeys.supportedModelId(
            requestedModelId,
            forRAM: DeviceCapabilities.totalRAMInGB
        )
    }

    private func shouldApplySettingsKey(
        _ key: String,
        encodedValue: Data,
        sourcePlatform: String?
    ) -> Bool {
        // Do not restore settings or engine selections for the removed
        // llama.cpp engine from an older iCloud backup.
        if LegacyLlamaMigration.legacySettingsKeys.contains(key) {
            return false
        }

        guard Self.platformSpecificSettingsKeys.contains(key) else {
            return true
        }

        if let sourcePlatform {
            return sourcePlatform == Self.currentSettingsPlatform
        }

        // Older payloads did not identify their source platform. Protect iOS
        // from restoring Ollama state from those legacy Mac backups while
        // preserving the existing behavior for other settings.
        guard !AIEngineType.localLLM.isSupportedOnCurrentPlatform else {
            return true
        }

        return !Self.ollamaSettingsKeys.contains(key)
    }

    private func applyLegacySensitiveSetting(_ rawValue: Any, forKey key: String) -> Bool {
        switch key {
        case KeychainSecretStore.openAIAPIKey,
             KeychainSecretStore.openAICompatibleAPIKey,
             KeychainSecretStore.googleAIStudioAPIKey,
             KeychainSecretStore.mistralAPIKey:
            guard let value = rawValue as? String else { return true }
            KeychainSecretStore.shared.setString(value, forKey: key)
            return true
        default:
            return false
        }
    }

    func isSensitiveSettingKey(_ key: String) -> Bool {
        let lowercase = key.lowercased()
        // Substring match for unambiguous credential fragments (e.g. "apikey", "secret")
        if Self.sensitiveSettingKeyFragments.contains(where: { lowercase.contains($0) }) {
            return true
        }
        // Suffix match for "token" variants to avoid false positives on keys
        // like "openAISummarizationMaxTokens" or "ollamaMaxTokens".
        return Self.sensitiveSettingExactSuffixes.contains { lowercase.hasSuffix($0) }
    }
}

// MARK: - CloudKit Error Extensions

extension CKError {
    var isRetryable: Bool {
        switch code {
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited:
            return true
        default:
            return false
        }
    }

    var userFriendlyDescription: String {
        switch code {
        case .networkUnavailable:
            return "Network unavailable. Please check your internet connection."
        case .networkFailure:
            return "Network error occurred. Please try again."
        case .notAuthenticated:
            return "Please sign in to iCloud in Settings."
        case .quotaExceeded:
            return "iCloud storage quota exceeded. Please free up space."
        case .serviceUnavailable:
            return "iCloud service is temporarily unavailable."
        case .requestRateLimited:
            return "Too many requests. Please wait and try again."
        default:
            return localizedDescription
        }
    }

    var suggestedRetryAfterSeconds: Double? {
        if let retryAfter = userInfo[CKErrorRetryAfterKey] as? NSNumber {
            return retryAfter.doubleValue
        }
        return nil
    }

    // MARK: - Debug Methods

    /// Debug method to check current Core Data state
    @MainActor
    func debugCoreDataState(appCoordinator: AppDataCoordinator) throws {
        // Debug logging removed - function kept for potential future use
        _ = try appCoordinator.coreDataManager.getAllRecordings()
        _ = try appCoordinator.coreDataManager.getAllSummaries()
    }

}

// MARK: - Network Monitor

class NetworkMonitor {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "NetworkMonitor")
    private let statusCallback: @Sendable (NetworkStatus) -> Void

    init(statusCallback: @escaping @Sendable (NetworkStatus) -> Void) {
        self.statusCallback = statusCallback

        // Skip network monitoring in preview environments
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" ||
                       ProcessInfo.processInfo.processName.contains("PreviewShell") ||
                       ProcessInfo.processInfo.arguments.contains("--enable-previews")

        if isPreview {
            statusCallback(.available)
            return
        }

        startMonitoring()
    }

    private func startMonitoring() {
        let statusCallback = statusCallback
        monitor.pathUpdateHandler = { path in
            let status: NetworkStatus

            if path.status == .satisfied {
                if path.isExpensive {
                    status = .limited
                } else {
                    status = .available
                }
            } else {
                status = .unavailable
            }

            statusCallback(status)
        }

        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }
}

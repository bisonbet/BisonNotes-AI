//
//  ContentView.swift
//  Audio Journal
//
//  Created by Tim Champ on 7/26/25.
//  Refactored on 7/28/25.
//

import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var recorderVM: AudioRecorderViewModel
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject var appCoordinator: AppDataCoordinator
    // Scene storage, not @State: the selection must survive iPhone Duo opening
    // and closing, iPad Split View resizes, and relaunch.
    @SceneStorage("selectedSection") private var selectedSection: SidebarItem = .record
    @AppStorage(AppAppearance.alwaysDarkKey) private var alwaysDark = false
    @State private var isInitialized = false
    @State private var initializationError: String?
    @State private var isFirstLaunch = false
    @State private var showingLocationPermission = false
    @State private var pendingActionButtonRecording = false
    @State private var showingAppleIntelligenceMigrationAlert = false
    @State private var showingLlamaCppRemovalAlert = false
    @State private var showingOllamaMigrationAlert = false
    @State private var showingAISettings = false
    @State private var showingWhisperKitRemovedAlert = false
    @State private var showingWhisperKitSwitchedAlert = false
    @State private var showingParakeetMigrationAlert = false
    @State private var showingFluidAudioSettings = false
    @State private var showingUnsupportedFileAlert = false
    @State private var showingCrashReport = false
    @StateObject private var downloadMonitor = OnDeviceAIDownloadMonitor.shared
    @ObservedObject private var transcriptionStarter = TranscriptionStarter.shared
    @State private var showSplash = true

    var body: some View {
        ZStack {
            Group {
                if !appCoordinator.storageState.isOperational {
                    PersistenceUnavailableView(state: appCoordinator.storageState)
                } else if isInitialized {
                    if isFirstLaunch {
                        firstLaunchView
                    } else {
                        mainContentView
                    }
                } else {
                    loadingView
                }
            }

            if shouldShowSplash && appCoordinator.storageState.isOperational {
                SplashView(isActive: $showSplash)
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .modifier(CompatibleSummaryFailureAlert(manager: .shared))
        .preferredColorScheme(AppAppearance.preferredColorScheme(alwaysDark: alwaysDark))
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onAppear {
            guard appCoordinator.storageState.isOperational else {
                showSplash = false
                return
            }
            DispatchQueue.main.async {
                initializeApp()
            }
            // XCTest terminates the app between UI tests without sending the normal
            // lifecycle callbacks. Do not present a false crash report over the next
            // deterministic UI-test launch.
            #if DEBUG
            let shouldShowCrashReport = AppLog.shared.previousSessionCrashed
                && !BisonNotesUITestSupport.isUITesting
            #else
            let shouldShowCrashReport = AppLog.shared.previousSessionCrashed
            #endif
            if shouldShowCrashReport {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    showingCrashReport = true
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("FirstSetupCompleted"))) { _ in
            isFirstLaunch = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("RequestLocationPermission"))) { _ in
            showingLocationPermission = true
            UserDefaults.standard.set(true, forKey: "hasAskedLocationPermission")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("SwitchToRecordTabForImport"))) { _ in
            selectedSection = .record
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("NavigateToSection"))) { notification in
            if let section = notification.object as? String,
               let item = SidebarItem(navigationName: section) {
                selectedSection = item
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("UnsupportedFileTypeFromShare"))) { _ in
            showingUnsupportedFileAlert = true
        }
        .onReceive(NotificationCenter.default.publisher(for: ActionButtonLaunchManager.localNotificationName)) { _ in
            handleActionButtonLaunchIfNeeded()
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            handleActionButtonLaunchIfNeeded()
        }
        .onChange(of: isInitialized) { _, initialized in
            if initialized && pendingActionButtonRecording {
                pendingActionButtonRecording = false
                triggerActionButtonRecording()
            }
        }
        .task {
            handleActionButtonLaunchIfNeeded()
        }
        .alert(
            "Transcription Completed With Warnings",
            isPresented: Binding(
                get: {
                    transcriptionStarter.lastTranscriptionWarning != nil
                        || transcriptionStarter.lastTranscriptCleanupWarning != nil
                },
                set: { isPresented in
                    if !isPresented {
                        transcriptionStarter.clearLastTranscriptionWarning()
                    }
                }
            )
        ) {
            Button("OK") {
                transcriptionStarter.clearLastTranscriptionWarning()
            }
        } message: {
            Text(
                [
                    transcriptionStarter.lastTranscriptionWarning?.userVisibleMessage,
                    transcriptionStarter.lastTranscriptCleanupWarning?.userVisibleMessage
                ]
                .compactMap { $0 }
                .joined(separator: "\n\n")
            )
        }
    }

    private var shouldShowSplash: Bool {
        #if DEBUG
        showSplash && !BisonNotesUITestSupport.isUITesting
        #else
        showSplash
        #endif
    }

    // MARK: - Extracted Sub-Views

    private var firstLaunchView: some View {
        SimpleSettingsView()
            .environmentObject(recorderVM)
            .environmentObject(appCoordinator)
            .onAppear {
                UserDefaults.standard.set(true, forKey: "hasCompletedFirstSetup")
            }
    }

    @ViewBuilder
    private var mainContentView: some View {
        Group {
            #if os(macOS)
            AdaptiveNavigationView()
                .environmentObject(recorderVM)
                .environmentObject(appCoordinator)
            #else
            // One view tree for every size class. Switching between a TabView and
            // a NavigationSplitView by size class rebuilt the whole interface each
            // time iPhone Duo opened or closed, losing the section, navigation and
            // any open sheet.
            tabContentView
            #endif
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            SummaryModelNotice()
        }
        .alert("Enable Location Services", isPresented: $showingLocationPermission) {
            Button("Continue") {
                recorderVM.locationManager.requestLocationPermission()
            }
        } message: {
            Text("We use your location to log where each recording happens, helping you organize and revisit your audio notes with helpful context.")
        }
        .alert("Apple Intelligence Has Been Removed", isPresented: $showingAppleIntelligenceMigrationAlert) {
            Button("Configure AI Settings") {
                showingAISettings = true
            }
        } message: {
            Text("Apple Intelligence has been removed from the app. Your settings have been moved to the current AI engine. Review AI Settings to download an MLX model or choose another provider.")
        }
        .alert("On Device AI Has Been Upgraded", isPresented: $showingLlamaCppRemovalAlert) {
            Button("Open AI Settings") {
                showingAISettings = true
            }
            Button("Later", role: .cancel) { }
        } message: {
            Text(
                "The older on-device engine has been removed and its downloaded models were "
                    + "deleted to reclaim storage. Your settings were moved to the closest "
                    + "On Device AI model, which needs to be downloaded before your next summary."
            )
        }
        .alert("Ollama Is Now Mac Only", isPresented: $showingOllamaMigrationAlert) {
            Button("OK") { }
        } message: {
            Text(
                "Ollama is now available only in the native macOS app. "
                    + "This device was switched to an on-device AI engine when supported. "
                    + "Open Setup → AI Settings to download or configure its model."
            )
        }
        .sheet(isPresented: $showingAISettings) {
            NavigationStack {
                AISettingsView()
                    .environmentObject(recorderVM)
                    .environmentObject(appCoordinator)
            }
            .nativeMacPresentationContext(.modalSheet)
            .nativeMacModalSizing(width: 760, height: 700)
#if os(macOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", role: .cancel) {
                        showingAISettings = false
                    }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("bisonnotes.ai-settings.close")
                }
            }
            .onExitCommand {
                showingAISettings = false
            }
#endif
        }
        .alert("Switched to Parakeet", isPresented: $showingWhisperKitSwitchedAlert) {
            Button("OK") { }
        } message: {
            Text("WhisperKit has been removed. We've automatically switched you to Parakeet, which is already downloaded and ready to use.")
        }
        .alert("On-Device Transcription Updated", isPresented: $showingWhisperKitRemovedAlert) {
            Button("Download Parakeet Model") {
                showingFluidAudioSettings = true
            }
            Button("Later", role: .cancel) { }
        } message: {
            Text("WhisperKit has been removed and replaced by Parakeet, our faster and more accurate on-device transcription engine. Your WhisperKit model files have been deleted to free up space. Please download the Parakeet model (~250 MB) to continue using on-device transcription.")
        }
        .alert("Transcription Engine Updated", isPresented: $showingParakeetMigrationAlert) {
            Button("Download Model") {
                showingFluidAudioSettings = true
            }
            Button("Later", role: .cancel) { }
        } message: {
            Text("Your transcription engine has been upgraded to Parakeet, a fast and accurate on-device engine. Please download the Parakeet model (~250MB) to continue transcribing audio.")
        }
        .sheet(isPresented: $showingFluidAudioSettings) {
            NavigationStack {
                FluidAudioSettingsView()
            }
            .nativeMacPresentationContext(.modalSheet)
            .nativeMacModalSizing(width: 760, height: 700)
#if os(macOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", role: .cancel) {
                        showingFluidAudioSettings = false
                    }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("bisonnotes.fluid-audio-settings.close")
                }
            }
            .onExitCommand {
                showingFluidAudioSettings = false
            }
#endif
        }
        .alert("Download Complete", isPresented: Binding(
            get: { downloadMonitor.showingCompletionAlert && !recorderVM.isRecording },
            set: { newValue in
                if !newValue {
                    downloadMonitor.showingCompletionAlert = false
                    downloadMonitor.reset()
                }
            }
        )) {
            Button("OK") {
                downloadMonitor.showingCompletionAlert = false
                downloadMonitor.reset()
            }
        } message: {
            Text(downloadMonitor.completionMessage)
        }
        .alert("Unsupported File Type", isPresented: $showingUnsupportedFileAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("This file type cannot be imported as a recording or transcript.")
        }
        .alert("Unexpected Shutdown", isPresented: $showingCrashReport) {
            Button("Send Report") {
                Task {
                    do {
                        let url = try await LogExporter.exportLogs()
                        LogEmailPresenter.shared.presentLogEmail(logFileURL: url) {}
                    } catch {
                        AppLog.shared.error("Failed to generate crash report: \(error.localizedDescription)", category: .general)
                    }
                }
            }
            Button("Dismiss", role: .cancel) { }
        } message: {
            Text("It looks like BisonNotes AI didn't shut down properly last time. Would you like to send a diagnostic report to help us fix this?")
        }
    }

    #if !os(macOS)
    /// A tab bar at compact width and a sidebar at regular width, from the same
    /// view tree, so the selected section and each tab's state carry across.
    private var tabContentView: some View {
        TabView(selection: $selectedSection) {
            ForEach(SidebarItem.allCases) { item in
                Tab(value: item) {
                    sectionContent(for: item)
                        .environmentObject(recorderVM)
                        .environmentObject(appCoordinator)
                } label: {
                    Label {
                        Text(item.rawValue)
                            .accessibilityIdentifier("bisonnotes.sidebar.\(item.rawValue.lowercased())")
                    } icon: {
                        Image(systemName: item.icon)
                    }
                }
            }
        }
        // No defaultAdaptableTabBarPlacement(.sidebar): in iPad portrait it
        // opens the sidebar as an overlay over the content on every launch.
        .tabViewStyle(.sidebarAdaptable)
        .tint(Color.bisonActionForeground)
    }

    @ViewBuilder
    private func sectionContent(for item: SidebarItem) -> some View {
        switch item {
        case .record:
            RecordingsView()
                .accessibilityIdentifier(BisonNotesAccessibilityID.tabRecord)
        case .transcripts:
            TranscriptsView()
                .accessibilityIdentifier(BisonNotesAccessibilityID.tabTranscripts)
        case .summaries:
            SummariesView()
                .accessibilityIdentifier(BisonNotesAccessibilityID.tabSummaries)
        case .settings:
            SimpleSettingsView()
                .accessibilityIdentifier(BisonNotesAccessibilityID.tabSetup)
        }
    }
    #endif

    private var loadingView: some View {
        VStack {
            ProgressView()
                .scaleEffect(1.5)
            Text(initializationError == nil ? "Loading..." : "Library could not be loaded")
                .padding(.top)

            if let error = initializationError {
                Text("Error: \(error)")
                    .foregroundColor(.red)
                    .font(.caption)
                    .padding(.top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.039, green: 0.086, blue: 0.157))
    }

    @MainActor
    private func initializeApp() {
        guard appCoordinator.storageState.isOperational else {
            showSplash = false
            return
        }

        #if DEBUG
        BisonNotesUITestSupport.prepareLaunchDataIfNeeded(appCoordinator: appCoordinator)
        #endif

        // Check if this is first launch
        let hasCompletedSetup = UserDefaults.standard.bool(forKey: "hasCompletedFirstSetup")
        isFirstLaunch = !hasCompletedSetup

        // Phase 6: Set AppDelegate reference to AudioRecorderViewModel for notification handling
        AppDelegate.recorderViewModel = recorderVM

        // Use a longer delay to ensure the app is fully loaded
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            Task { @MainActor in
                guard appCoordinator.storageState.isOperational else { return }

                do {
                    // Check if Core Data has recordings, if not, trigger migration
                    let coreDataRecordings = try appCoordinator.getAllRecordingsWithData()
                    if coreDataRecordings.isEmpty {
                        AppLog.shared.log("No recordings found in Core Data, triggering migration...", category: .general)
                        let migrationManager = DataMigrationManager()
                        await migrationManager.performDataMigration()
                        AppLog.shared.log("Migration completed", category: .general)
                    } else {
                        // Core Data has existing recordings

                        try appCoordinator.syncRecordingURLs()

                        // Clean up any orphaned records and missing files
                        let cleanedCount = try appCoordinator.cleanupOrphanedRecordings()
                        let fixedCount = try appCoordinator.fixIncompletelyDeletedRecordings()

                        // Also clean up recordings that reference missing files
                        let missingFileCount = try appCoordinator.cleanupRecordingsWithMissingFiles()

                        let totalCleaned = cleanedCount + fixedCount + missingFileCount

                        if totalCleaned > 0 {
                            AppLog.shared.log("Cleaned up \(totalCleaned) orphaned records (\(cleanedCount) orphaned, \(fixedCount) incomplete deletions, \(missingFileCount) missing files)", category: .general)
                        }

                        // Check if any recordings have transcripts in Core Data
                        let recordingsWithTranscripts = coreDataRecordings.filter { $0.transcript != nil }
                        if recordingsWithTranscripts.isEmpty {
                            AppLog.shared.log("Recordings found but no transcripts in Core Data, triggering migration...", category: .general)
                            let migrationManager = DataMigrationManager()
                            await migrationManager.performDataMigration()
                            AppLog.shared.log("Migration completed", category: .general)
                        } else {
                            // Core Data has existing transcripts, no migration needed
                        }
                    }

                    // Initialize the recorder view model on main thread
                    await recorderVM.initialize()

                    // Set the app coordinator for the recorder
                    recorderVM.setAppCoordinator(appCoordinator)

                    // Set up the enhanced file manager with the coordinator
                    EnhancedFileManager.shared.setCoordinator(appCoordinator)
                    // Queued transcript cleanups read and save through the
                    // coordinator, so they resume only once it is set.
                    TranscriptCleanupQueue.shared.start()

                    // Add a small delay to ensure everything is properly set up
                    try await Task.sleep(nanoseconds: 200_000_000) // 0.2 seconds

                    isInitialized = true

                    // Show location permission prompt after initialization (only if not first launch)
                    if !isFirstLaunch && !UserDefaults.standard.bool(forKey: "hasAskedLocationPermission") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                            showingLocationPermission = true
                            UserDefaults.standard.set(true, forKey: "hasAskedLocationPermission")
                        }
                    }

                    // Check if we need to show Apple Intelligence migration alert
                    if !isFirstLaunch && UserDefaults.standard.bool(forKey: "showAppleIntelligenceMigrationAlert") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            showingAppleIntelligenceMigrationAlert = true
                            UserDefaults.standard.removeObject(forKey: "showAppleIntelligenceMigrationAlert")
                        }
                    }

                    // Check if a legacy llama.cpp selection was moved to MLX.
                    if !isFirstLaunch && UserDefaults.standard.bool(forKey: "showLlamaCppRemovalAlert") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            showingLlamaCppRemovalAlert = true
                            UserDefaults.standard.removeObject(forKey: "showLlamaCppRemovalAlert")
                        }
                    }

                    // Check if a legacy Ollama selection was moved off iOS/iPadOS.
                    if !isFirstLaunch && UserDefaults.standard.bool(forKey: "showOllamaMigrationAlert") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            showingOllamaMigrationAlert = true
                            UserDefaults.standard.removeObject(forKey: "showOllamaMigrationAlert")
                        }
                    }

                    // Check if we need to show Parakeet migration alert (Apple Transcription → Parakeet)
                    if !isFirstLaunch && UserDefaults.standard.bool(forKey: "showParakeetMigrationSettings") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            showingParakeetMigrationAlert = true
                            UserDefaults.standard.removeObject(forKey: "showParakeetMigrationSettings")
                        }
                    }

                    // Show appropriate alert for former WhisperKit users
                    if !isFirstLaunch && UserDefaults.standard.bool(forKey: "showWhisperKitSwitchedToParakeet") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            showingWhisperKitSwitchedAlert = true
                            UserDefaults.standard.removeObject(forKey: "showWhisperKitSwitchedToParakeet")
                        }
                    } else if !isFirstLaunch && UserDefaults.standard.bool(forKey: "showWhisperKitRemovedAlert") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            showingWhisperKitRemovedAlert = true
                            UserDefaults.standard.removeObject(forKey: "showWhisperKitRemovedAlert")
                        }
                    }
                } catch {
                    initializationError = error.localizedDescription
                    showSplash = false
                    isInitialized = false
                }
            }
        }
    }

    private func handleActionButtonLaunchIfNeeded() {
        guard appCoordinator.storageState.isOperational else {
            AppLog.shared.coreData(
                "Action Button recording request retained because local storage is unavailable",
                level: .fault
            )
            return
        }
        if ActionButtonLaunchManager.consumeRecordingRequest() {
            AppLog.shared.log("Action button recording requested", level: .debug, category: .general)
            if isInitialized {
                AppLog.shared.log("App is initialized, triggering recording immediately", level: .debug, category: .general)
                triggerActionButtonRecording()
            } else {
                AppLog.shared.log("App not initialized yet, setting pending flag", level: .debug, category: .general)
                pendingActionButtonRecording = true
            }
        } else {
        }
    }

    private func triggerActionButtonRecording() {
        AppLog.shared.log("Triggering action button recording", level: .debug, category: .general)
        selectedSection = .record

        DispatchQueue.main.async {
            AppLog.shared.log("Action button: isRecording=\(recorderVM.isRecording), isStartingRecording=\(recorderVM.isStartingRecording)", level: .debug, category: .general)
            if !recorderVM.isRecording && !recorderVM.isStartingRecording {
                recorderVM.startRecording()
            }
        }
    }
}

/// A storage failure is intentionally distinct from a successful empty library.
/// The screen provides only non-destructive recovery guidance; slice A does not
/// replace or rebuild the failed store in-process.
struct PersistenceUnavailableView: View {
    let state: PersistenceStoreState

    var body: some View {
        ContentUnavailableView {
            Label("Library Storage Unavailable", systemImage: "externaldrive.badge.xmark")
        } description: {
            Text(
                "\(state.userFacingMessage) Close and reopen BisonNotes AI to retry. "
                    + "Do not delete or move the app's library files."
            )
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Library storage unavailable")
        .accessibilityValue(state.userFacingMessage)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.039, green: 0.086, blue: 0.157))
    }
}

#Preview {
    ContentView()
        .environmentObject(AudioRecorderViewModel())
        .environmentObject(AppDataCoordinator())
        .environmentObject(FileImportManager())
        .environmentObject(TranscriptImportManager())
        .environment(\.managedObjectContext, PersistenceController.preview.container.viewContext)
}

private struct SummaryModelNotice: View {
    @AppStorage(SummaryModelMigration.noticeKey) private var message: String?

    var body: some View {
        if let message {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Summary model updated").font(.headline)
                    Text(message)
                    Text("You can choose another model in Setup → AI Settings.")
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Dismiss") { self.message = nil }
            }
            .padding()
            .background(.regularMaterial)
        }
    }
}

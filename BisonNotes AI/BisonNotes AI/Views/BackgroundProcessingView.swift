//
//  BackgroundProcessingView.swift
//  Audio Journal
//
//  Background processing status and job management view
//

import SwiftUI

struct BackgroundProcessingView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var processingManager = BackgroundProcessingManager.shared
    @State private var selectedJob: ProcessingJob?
    @Environment(\.nativeMacPresentationContext) private var presentationContext
    @State private var showingCleanupConfirmation = false
    @State private var showingCancelAllConfirmation = false
    @State private var showingClearAllConfirmation = false
    @State private var actionError: String?

    private var isNativeMacModelessWindow: Bool {
        if case .modelessWindow = presentationContext {
            return true
        }
        return false
    }

    var body: some View {
        let _ = AppLog.shared.backgroundProcessing("BackgroundProcessingView body: activeJobs.count = \(processingManager.activeJobs.count)", level: .debug)
        PlatformSettingsNavigationStack {
            VStack(spacing: 0) {
                // Header with overall status
                headerSection

                if !processingManager.recoveryIssues.isEmpty {
                    recoveryIssuesSection
                }

                // Active jobs list
                if !processingManager.activeJobs.isEmpty {
                    jobsListSection
                } else if processingManager.recoveryIssues.isEmpty {
                    emptyStateSection
                } else {
                    recoveryOnlyStateSection
                }

                Spacer()
            }
            .navigationTitle("Background Processing")
            .navigationBarTitleDisplayMode(.large)
            .sheet(item: $selectedJob) { job in
                JobDetailView(job: job)
                    .nativeMacModalSizing(width: 620, height: 540)
                    .nativeMacPresentationContext(.modalSheet)
            }
            .modifier(BackgroundProcessingWindowChrome(
                isNativeMacModelessWindow: isNativeMacModelessWindow,
                processingManager: processingManager,
                showingCleanupConfirmation: $showingCleanupConfirmation,
                showingCancelAllConfirmation: $showingCancelAllConfirmation,
                showingClearAllConfirmation: $showingClearAllConfirmation,
                actionError: $actionError
            ))
            .alert("Background Processing Error", isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )) {
                Button("OK", role: .cancel) { actionError = nil }
            } message: {
                Text(actionError ?? "The requested background-processing action could not be completed.")
            }
        }
    }

    private var headerSection: some View {
        VStack(spacing: 16) {
            // Overall status card
            VStack(spacing: 12) {
                HStack {
                    Image(systemName: statusIcon)
                        .font(.title2)
                        .foregroundColor(statusColor)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Processing Status")
                            .font(.headline)
                            .foregroundColor(.primary)

                        Text(processingManager.processingStatus.displayName)
                            .font(.subheadline)
                            .foregroundColor(statusColor)
                    }

                    Spacer()

                    if processingManager.processingStatus == .processing {
                        ProgressView()
                            .scaleEffect(0.8)
                    }
                }

                // Progress bar for overall processing
                if processingManager.processingStatus == .processing {
                    ProgressView(value: overallProgress)
                        .progressViewStyle(LinearProgressViewStyle())
                        .padding(.top, 4)
                }
            }
            .padding()
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(.systemGray6))
            )
            .padding(.horizontal)

            // Quick stats
            HStack(spacing: 12) {
                StatCard(
                    title: "Queued",
                    value: "\(processingManager.activeJobs.filter { $0.status == .queued }.count)",
                    icon: "clock.fill",
                    color: .orange
                )

                StatCard(
                    title: "Active",
                    value: "\(processingManager.activeJobs.filter { $0.status == .processing }.count)",
                    icon: "gear",
                    color: .bisonActionForeground
                )

                StatCard(
                    title: "Done",
                    value: "\(processingManager.activeJobs.filter { $0.status == .completed }.count)",
                    icon: "checkmark.circle.fill",
                    color: .green
                )

                StatCard(
                    title: "Failed",
                    value: "\(processingManager.activeJobs.filter { $0.status.isError || $0.status.isCancelled }.count)",
                    icon: "exclamationmark.triangle.fill",
                    color: .red
                )
            }
            .padding(.horizontal)
        }
        .padding(.top)
    }

    private var jobsListSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Jobs")
                .font(.headline)
                .padding(.horizontal)

            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(processingManager.activeJobs) { job in
                        JobCard(job: job) {
                            #if os(macOS)
                            openWindow(id: NativeWindowID.processingJob, value: job.id)
                            #else
                            selectedJob = job
                            #endif
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private var recoveryIssuesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Recovery Needed", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundColor(.orange)

            ForEach(processingManager.recoveryIssues) { issue in
                VStack(alignment: .leading, spacing: 6) {
                    Text(issue.recordingName ?? "Processing job")
                        .font(.subheadline.weight(.semibold))
                    Text(issue.message)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(
                        issue.isDurablyQuarantined
                            ? "The job was retained and will not run automatically."
                            : "The job was retained, but its recovery state could not be saved; processing is withheld."
                    )
                    .font(.caption2)
                    .foregroundColor(.orange)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.orange.opacity(0.12))
                )
            }
        }
        .padding(.horizontal)
        .padding(.top, 12)
        .accessibilityIdentifier("backgroundProcessingRecoveryIssues")
    }

    private var emptyStateSection: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 60))
                .foregroundColor(.green)

            Text("No Active Jobs")
                .font(.title2)
                .fontWeight(.semibold)
                .foregroundColor(.primary)

            Text("All processing jobs have been completed or there are no pending jobs.")
                .font(.body)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var recoveryOnlyStateSection: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 60))
                .foregroundColor(.orange)

            Text("Review Required")
                .font(.title2)
                .fontWeight(.semibold)
                .foregroundColor(.primary)

            Text("Saved processing jobs need review. No job was started automatically.")
                .font(.body)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var statusIcon: String {
        switch processingManager.processingStatus {
        case .ready:
            return "circle.dashed"
        case .queued:
            return "clock"
        case .processing:
            return "gear"
        case .completed:
            return "checkmark.circle"
        case .failed:
            return "exclamationmark.triangle"
        case .cancelled:
            return "xmark.circle"
        case .interrupted:
            return "pause.circle"
        }
    }

    private var statusColor: Color {
        switch processingManager.processingStatus {
        case .ready:
            return .mint
        case .queued:
            return .orange
        case .processing:
            return .bisonActionForeground
        case .completed:
            return .green
        case .failed:
            return .red
        case .cancelled:
            return .gray
        case .interrupted:
            return .yellow
        }
    }

    private var overallProgress: Double {
        let completedJobs = processingManager.activeJobs.filter { $0.status == .completed }.count
        let totalJobs = processingManager.activeJobs.count
        return totalJobs > 0 ? Double(completedJobs) / Double(totalJobs) : 0.0
    }
}

private struct BackgroundProcessingWindowChrome: ViewModifier {
    let isNativeMacModelessWindow: Bool
    let processingManager: BackgroundProcessingManager
    @Binding var showingCleanupConfirmation: Bool
    @Binding var showingCancelAllConfirmation: Bool
    @Binding var showingClearAllConfirmation: Bool
    @Binding var actionError: String?
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .toolbar {
                #if os(macOS)
                if !isNativeMacModelessWindow {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                }
                ToolbarItem(placement: .secondaryAction) {
                    maintenanceMenu
                }
                #else
                ToolbarItem(placement: .navigationBarLeading) {
                    SheetDoneButton { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    maintenanceMenu
                }
                #endif
            }
            .confirmationDialog(
                "Clean Up Completed Jobs?",
                isPresented: $showingCleanupConfirmation,
                titleVisibility: .visible
            ) {
                Button("Clean Up Jobs", role: .destructive) {
                    cleanupCompletedJobs()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Completed, failed, cancelled, and interrupted jobs will be removed from the activity history.")
            }
            .confirmationDialog(
                "Cancel All Jobs?",
                isPresented: $showingCancelAllConfirmation,
                titleVisibility: .visible
            ) {
                Button("Cancel All Jobs", role: .destructive) {
                    cancelAllJobs()
                }
                Button("Keep Jobs", role: .cancel) { }
            } message: {
                Text("Active and queued jobs will stop. Their history will remain available.")
            }
            .confirmationDialog(
                "Clear All Jobs?",
                isPresented: $showingClearAllConfirmation,
                titleVisibility: .visible
            ) {
                Button("Clear All Jobs", role: .destructive) {
                    clearAllJobs()
                }
                Button("Keep Jobs", role: .cancel) { }
            } message: {
                Text(
                    "All background-processing jobs, including active entries, "
                        + "will be removed from the activity history."
                )
            }
    }

    private var maintenanceMenu: some View {
        Menu {
            Button("Cleanup Completed Jobs", role: .destructive) {
                showingCleanupConfirmation = true
            }

            Button("Cancel All Jobs", role: .destructive) {
                showingCancelAllConfirmation = true
            }

            Divider()

            Button("Clear All Jobs", role: .destructive) {
                showingClearAllConfirmation = true
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Background Processing Actions")
        .help("Background Processing Actions")
    }

    private func cleanupCompletedJobs() {
        Task {
            do {
                try await processingManager.cleanupCompletedJobs()
            } catch {
                await MainActor.run {
                    self.actionError = error.localizedDescription
                }
            }
        }
    }

    private func cancelAllJobs() {
        Task {
            await processingManager.cancelAllJobs()
        }
    }

    @MainActor
    private func clearAllJobs() {
        Task { @MainActor in
            do {
                try await processingManager.clearAllJobs()
            } catch {
                self.actionError = error.localizedDescription
            }
        }
    }
}

// MARK: - Supporting Views

struct StatCard: View {
    let title: String
    let value: String
    let icon: String
    let color: Color

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.body)
                .foregroundColor(color)

            Text(value)
                .font(.title3)
                .fontWeight(.bold)
                .foregroundColor(.primary)

            Text(title)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(.systemGray6))
        )
    }
}

private struct LocalJobProgress: View {
    let job: ProcessingJob
    var showPercentage = false
    @ObservedObject private var progressStore = BackgroundProcessingManager.shared.mlxProgress

    var body: some View {
        if BackgroundProcessingManager.shared.currentJob?.id == job.id, let progress = progressStore.value {
            ProgressView(value: 0.3 + 0.5 * progress.fraction)
            Text(progress.description)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        } else {
            ProgressView(value: job.progress)
                .progressViewStyle(.linear)
            if showPercentage {
                Text("\(Int(job.progress * 100))%")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct JobCard: View {
    let job: ProcessingJob
    let onTap: () -> Void
    @ObservedObject private var processingManager = BackgroundProcessingManager.shared
    @State private var currentTime = Date()
    @State private var timer: Timer?
    @State private var showingCancelConfirmation = false

    private var isCancellable: Bool {
        job.status == .processing || job.status == .queued || job.isPausedLocalSummary
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(job.recordingName)
                            .font(.headline)
                            .foregroundColor(.primary)
                            .lineLimit(1)

                        Text(job.type.displayName)
                            .font(.subheadline)
                            .foregroundColor(.secondary)

                        if let model = job.modelName {
                            Text(model)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        LocalJobBadge(job: job)

                        if isCancellable {
                            Button(role: .destructive) {
                                showingCancelConfirmation = true
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.red)
                                    .font(.title3)
                            }
                            .accessibilityLabel("Cancel Job for \(job.recordingName)")
                            .accessibilityHint("Stops this queued or active job after confirmation.")
                            .help("Cancel Job")
                        }
                    }
                }

                // Progress bar
                if job.status == .processing {
                    LocalJobProgress(job: job)
                }

                // Time information
                HStack {
                    if job.status == .processing {
                        Text("Running: \(formatDuration(currentTime.timeIntervalSince(job.startTime)))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .onAppear {
                                timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                                    Task { @MainActor in
                                        currentTime = Date()
                                    }
                                }
                            }
                            .onDisappear {
                                timer?.invalidate()
                                timer = nil
                            }
                    } else if job.status == .completed, let completionTime = job.completionTime {
                        Text("Duration: \(formatDuration(completionTime.timeIntervalSince(job.startTime)))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else if job.status == .queued {
                        Text("Queued \(job.startTime, style: .relative) ago")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        Text("Started: \(job.startTime, style: .relative) ago")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Spacer()

                    if job.status == .completed, let completionTime = job.completionTime {
                        Text(formatCompletionTime(completionTime))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                // Error message if failed
                if case .failed(let error) = job.status {
                    let message = job.pauseMessage ?? "Error: \(error)"
                    Text(job.stoppedForHeat ? "Paused for cooling. Tap for resume options." : message)
                        .font(.caption)
                        .foregroundColor(job.isPausedLocalSummary ? .orange : .red)
                        .lineLimit(2)
                }

                // Interrupted reason
                if case .interrupted(let reason) = job.status {
                    Text(reason)
                        .font(.caption)
                        .foregroundColor(.orange)
                        .lineLimit(2)
                }
            }
            .padding()
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(.systemGray6))
            )
        }
        .buttonStyle(PlainButtonStyle())
        .confirmationDialog(
            "Cancel Job?",
            isPresented: $showingCancelConfirmation,
            titleVisibility: .visible
        ) {
            Button("Cancel Job", role: .destructive) {
                Task {
                    await processingManager.cancelJob(id: job.id)
                }
            }
            Button("Keep Job", role: .cancel) { }
        } message: {
            Text("This will stop the queued or active job for \(job.recordingName).")
        }
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60

        if minutes > 0 {
            return "\(minutes)m \(seconds)s"
        } else {
            return "\(seconds)s"
        }
    }

    private func formatCompletionTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM dd, HH:mm"
        return formatter.string(from: date)
    }
}

private struct LocalJobBadge: View {
    let job: ProcessingJob

    var body: some View {
        if job.isPausedLocalSummary {
            Label("Paused", systemImage: job.stoppedForHeat ? "thermometer.medium" : "pause.circle")
                .font(.caption)
                .foregroundStyle(.orange)
        } else {
            StatusBadge(status: convertJobStatus(job.status))
        }
    }
}

struct StatusBadge: View {
    let status: ProcessingStatus

    var body: some View {
        Text(status.description)
            .font(.caption)
            .fontWeight(.medium)
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(statusColor)
            )
    }

    private var statusColor: Color {
        switch status {
        case .notStarted:
            return .gray
        case .queued:
            return .orange
        case .processing:
            return .bisonActionForeground
        case .completed:
            return .green
        case .failed:
            return .red
        case .cancelled:
            return .gray
        case .interrupted:
            return .yellow
        }
    }
}

struct JobDetailView: View {
    private let originalJob: ProcessingJob

    init(job: ProcessingJob) {
        originalJob = job
    }

    private var job: ProcessingJob {
        processingManager.activeJobs.first { $0.id == originalJob.id } ?? originalJob
    }

    @ObservedObject private var processingManager = BackgroundProcessingManager.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.nativeMacPresentationContext) private var presentationContext
    @State private var currentTime = Date()
    @State private var timer: Timer?
    @State private var showingCancelConfirmation = false

    private var isNativeMacModelessWindow: Bool {
        if case .modelessWindow = presentationContext {
            return true
        }
        return false
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Job header
                    VStack(alignment: .leading, spacing: 8) {
                        Text(job.recordingName)
                            .font(.title2)
                            .fontWeight(.bold)

                        Text(job.type.displayName)
                            .font(.subheadline)
                            .foregroundColor(.secondary)

                        if let model = job.modelName {
                            Text("Model: \(model)")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    // Status and progress
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Status")
                            .font(.headline)

                        HStack {
                            LocalJobBadge(job: job)
                            Spacer()
                        }

                        if job.status == .processing {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Progress")
                                    .font(.subheadline)
                                    .fontWeight(.medium)

                                LocalJobProgress(job: job, showPercentage: true)
                            }
                        }
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    // Timing information
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Timing")
                            .font(.headline)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Started:")
                                Spacer()
                                Text(job.startTime, style: .time)
                            }

                            if job.status == .processing {
                                HStack {
                                    Text("Running:")
                                    Spacer()
                                    Text(formatDuration(currentTime.timeIntervalSince(job.startTime)))
                                }
                                .onAppear {
                                    timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                                        Task { @MainActor in
                                            currentTime = Date()
                                        }
                                    }
                                }
                                .onDisappear {
                                    timer?.invalidate()
                                    timer = nil
                                }
                            } else if let completionTime = job.completionTime {
                                HStack {
                                    Text("Ended:")
                                    Spacer()
                                    Text(formatCompletionTime(completionTime))
                                }

                                HStack {
                                    Text("Duration:")
                                    Spacer()
                                    Text(formatDuration(completionTime.timeIntervalSince(job.startTime)))
                                }
                            }
                        }
                        .font(.subheadline)
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    // Engine information
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Engine")
                            .font(.headline)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Engine:")
                                Spacer()
                                Text(job.type.engineName)
                            }

                            if let model = job.modelName {
                                HStack {
                                    Text("Model:")
                                    Spacer()
                                    Text(model)
                                }
                            }
                        }
                        .font(.subheadline)
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    // Chunk information
                    if let chunks = job.chunks, !chunks.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("File Chunks")
                                .font(.headline)

                            Text("Processing \(chunks.count) chunks")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    // Error details
                    if case .failed(let error) = job.status {
                        VStack(alignment: .leading, spacing: 12) {
                            let heading = job.isPausedLocalSummary ? "Summary paused" : "Error Details"
                            Text(job.stoppedForHeat ? "Paused for cooling" : heading)
                                .font(.headline)

                            Text(job.pauseMessage ?? error)
                                .font(.body)
                                .foregroundColor(job.isPausedLocalSummary ? .orange : .red)
                                .padding()
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(Color.red.opacity(0.1))
                                )
                        }
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    // Interrupted details
                    if case .interrupted(let reason) = job.status {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Interrupted")
                                .font(.headline)

                            Text(reason)
                                .font(.body)
                                .foregroundColor(.orange)
                                .padding()
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(Color.orange.opacity(0.1))
                                )
                        }
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    if job.canRetryLocalSummary {
                        LocalSummaryRetryView(jobID: job.id)
                    }

                    // Cancel button for active/queued jobs
                    if job.status == .processing || job.status == .queued || job.isPausedLocalSummary {
                        Button(role: .destructive) {
                            showingCancelConfirmation = true
                        } label: {
                            HStack {
                                Image(systemName: "xmark.circle.fill")
                                Text("Cancel Job")
                            }
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.red, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundColor(.white)
                        }
                        .accessibilityLabel("Cancel Job for \(job.recordingName)")
                        .accessibilityHint("Stops this queued or active job after confirmation.")
                    }

                    Spacer()
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Job Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                #if os(macOS)
                if !isNativeMacModelessWindow {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") {
                            dismiss()
                        }
                    }
                }
                #else
                ToolbarItem(placement: .navigationBarTrailing) {
                    SheetDoneButton {
                        dismiss()
                    }
                }
                #endif
            }
            .confirmationDialog(
                "Cancel Job?",
                isPresented: $showingCancelConfirmation,
                titleVisibility: .visible
            ) {
                Button("Cancel Job", role: .destructive) {
                    Task {
                        await processingManager.cancelJob(id: job.id)
                        dismiss()
                    }
                }
                Button("Keep Job", role: .cancel) { }
            } message: {
                Text("This will stop the queued or active job for \(job.recordingName).")
            }
        }
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60

        if minutes > 0 {
            return "\(minutes)m \(seconds)s"
        } else {
            return "\(seconds)s"
        }
    }

    private func formatCompletionTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM dd, yyyy HH:mm:ss"
        return formatter.string(from: date)
    }
}

// MARK: - Helper Functions

private func convertJobStatus(_ jobStatus: JobProcessingStatus) -> ProcessingStatus {
    switch jobStatus {
    case .ready:
        return .notStarted
    case .queued:
        return .queued
    case .processing:
        return .processing
    case .completed:
        return .completed
    case .failed:
        return .failed
    case .cancelled:
        return .cancelled
    case .interrupted:
        return .interrupted
    }
}

#Preview {
    BackgroundProcessingView()
}

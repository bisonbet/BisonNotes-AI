import SwiftUI

struct LocalSummaryRetryView: View {
    let jobID: UUID
    @ObservedObject private var manager = BackgroundProcessingManager.shared
    @State private var retryError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if manager.activeJobs.contains(where: { $0.id == jobID && $0.isPausedLocalSummary }) {
                Toggle("Resume automatically in foreground", isOn: Binding(
                    get: { manager.coolingJobs.contains(jobID) },
                    set: { manager.setCoolingResume(jobID, enabled: $0) }
                ))
                Text("When enabled, work resumes with BisonNotes open at normal temperature or after more than "
                     + "30 seconds at Fair. If cooling is detected in the background, "
                     + "a notification will ask you to reopen BisonNotes when notifications are enabled.")
                    .font(.caption)
            }
            Text("Retry with the selected local model. Matching completed parts will be reused.")
                .font(.subheadline)
            let job = manager.activeJobs.first { $0.id == jobID }
            if job?.offersSectioned == true {
                Button("Continue in Sectioned Mode") { retry(withoutThinking: true, sectioned: true) }
                    .buttonStyle(.borderedProminent)
            } else if job?.status.errorMessage?.hasPrefix(MLXStageFailure.prefix) != true {
                Button("Retry Without Thinking") { retry(withoutThinking: true) }
                    .buttonStyle(.borderedProminent)
            }
            Button("Retry With Current Settings") { retry(withoutThinking: false) }
            if let retryError {
                Text(retryError).foregroundStyle(.orange)
            }
        }
    }

    private func retry(withoutThinking: Bool, sectioned: Bool = false) {
        retryError = nil
        Task {
            do {
                try await BackgroundProcessingManager.shared.retryLocalSummary(
                    id: jobID, withoutThinking: withoutThinking, sectioned: sectioned
                )
            } catch {
                retryError = error.localizedDescription
            }
        }
    }
}

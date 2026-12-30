import SwiftUI

/// Presents terminal compatible model failures in the foreground, without relying on notifications.
@MainActor
struct CompatibleSummaryFailureAlert: ViewModifier {
    @ObservedObject var manager: SummaryManager

    private var failure: SummarizationError? {
        guard manager.showingErrorAlert,
              case .summarization(let error)? = manager.currentError else { return nil }
        switch error {
        case .responseTruncated, .unusableModelResponse:
            return error
        default:
            return nil
        }
    }

    func body(content: Content) -> some View {
        content.alert(
            "Summary Could Not Be Generated",
            isPresented: Binding(
                get: { failure != nil },
                set: { presented in
                    if !presented {
                        manager.currentError = nil
                        manager.showingErrorAlert = false
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {
                manager.currentError = nil
                manager.showingErrorAlert = false
            }
        } message: {
            Text(failure?.localizedDescription ?? "The AI response could not be used. Try another model or shorten the transcript.")
        }
    }
}

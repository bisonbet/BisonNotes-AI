import SwiftUI

enum MLXProcessingMode: String, CaseIterable, Sendable {
    case quick = "Quick"
    case sectioned = "Sectioned"
    case comprehensive = "Comprehensive"

    static let key = "localSummaryProcessingMode"
    #if os(macOS)
    static let platformDefault = Self.comprehensive
    #else
    static let platformDefault = Self.sectioned
    #endif

    static var current: Self {
        let defaults = UserDefaults.standard
        let jobValue = MLXSummaryJob.current.flatMap { defaults.string(forKey: jobKey($0.id)) }
        return Self(rawValue: jobValue ?? defaults.string(forKey: key) ?? "") ?? platformDefault
    }

    static func jobKey(_ id: UUID) -> String { "\(key).\(id)" }

    var explanation: String {
        switch self {
        case .quick:
            return "Uses the largest practical excerpts. Faster, sometimes shorter. Thinking is off."
        case .sectioned:
            return "Writes topic sections separately. Connections across sections can be missed. Thinking is off."
        case .comprehensive:
            return "Maps the conversation, writes sections and reviews them together. "
                + "Takes longer and can warm your device. Light thinking is available for review while cool."
        }
    }
}

struct MLXModePicker: View {
    @Binding var selection: MLXProcessingMode

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Processing Mode", selection: $selection) {
                ForEach(MLXProcessingMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu)
            Text(selection.explanation).font(.caption).foregroundStyle(.secondary)
        }
    }
}

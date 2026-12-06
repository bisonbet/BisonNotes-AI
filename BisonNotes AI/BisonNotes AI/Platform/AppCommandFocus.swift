//
//  AppCommandFocus.swift
//  BisonNotes AI
//

import SwiftUI

/// An action supplied by the currently focused summary scene so app-level
/// commands act on one window instead of broadcasting to every open summary.
///
/// Equal when it targets the same summary. The detail publishes a fresh
/// closure on every render, and the app's `@FocusedValue` re-renders the whole
/// scene whenever the value changes. Comparing closures counted every render
/// as a change, so the scene and the detail re-rendered each other without
/// end — on iOS 27 that kept replacing an open menu, and the Summary Prompt
/// picker ignored every tap.
struct SummaryExportAction: Equatable {
    let summaryID: UUID
    let perform: () -> Void

    static func == (lhs: SummaryExportAction, rhs: SummaryExportAction) -> Bool {
        lhs.summaryID == rhs.summaryID
    }
}

/// An action supplied by the currently focused transcript editor so the app's
/// File > Save command targets only the active document window.
struct TranscriptSaveAction {
    let perform: () -> Void
}

private struct SummaryExportActionKey: FocusedValueKey {
    typealias Value = SummaryExportAction
}

private struct TranscriptSaveActionKey: FocusedValueKey {
    typealias Value = TranscriptSaveAction
}

extension FocusedValues {
    var summaryExportAction: SummaryExportAction? {
        get { self[SummaryExportActionKey.self] }
        set { self[SummaryExportActionKey.self] = newValue }
    }

    var transcriptSaveAction: TranscriptSaveAction? {
        get { self[TranscriptSaveActionKey.self] }
        set { self[TranscriptSaveActionKey.self] = newValue }
    }
}

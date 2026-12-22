import SwiftUI
@preconcurrency import MapKit
import Contacts
@preconcurrency import CoreLocation
#if canImport(UIKit)
import UIKit
#endif
import LinkPresentation
import UniformTypeIdentifiers
import PDFKit
import QuickLook

private actor SummaryGeocodeCache {
    enum Entry: Sendable {
        case address(String)
        case empty
    }

    private var storage: [String: Entry] = [:]

    func entry(for key: String) -> Entry? {
        storage[key]
    }

    func store(_ entry: Entry, for key: String) {
        storage[key] = entry
    }
}

private let summaryGeocodeCache = SummaryGeocodeCache()

struct SummaryDetailView: View {
    @Environment(\.openWindow) private var openWindow
    let recording: RecordingFile
    @State private var summaryData: EnhancedSummaryData
    @Environment(\.dismiss) private var dismiss
    @Environment(\.nativeMacPresentationContext) private var nativeMacPresentationContext
    @Environment(\.embeddedDetailClose) private var embeddedDetailClose
    @EnvironmentObject var appCoordinator: AppDataCoordinator
    @State private var locationAddress: String?
    @ObservedObject private var processingManager = BackgroundProcessingManager.shared
    @State private var isRegenerating = false
    @State private var regenerationMode = MLXProcessingMode.current
    /// The prompt Regenerate uses, starting from this summary's own.
    @State private var regenerationPromptID: String
    /// A transcript this short is shown as-is, so no prompt would run and the
    /// picker is hidden.
    @State private var transcriptIsShownAsIs = false
    @AppStorage(BetaFeatures.masterStorageKey) private var betaFeaturesEnabled = false
    @AppStorage(BetaFeature.customSummaryPrompt.storageKey) private var summaryPromptBetaEnabled = false
    @State private var regeneratingJobId: UUID?
    @State private var showingRegenerationAlert = false
    @State private var regenerationError: String?
    @State private var sectionedRetryID: UUID?
    @State private var showingDeleteConfirmation = false
    @State private var showingLocationDetail = false
    @State private var showingTitleSelector = false
    @State private var editingTitle: TitleItem?
    @State private var customTitleText = ""
    @State private var isUpdatingRecordingName = false
    @State private var showingDateEditor = false
    @State private var editingDate = Date()
    @State private var editingTime = Date()
    @State private var isUpdatingDate = false
    @State private var showingLocationPicker = false
    @State private var isUpdatingLocation = false
    @State private var showingAIWarning = false
    @State private var isExporting = false
    @State private var activeExportFormat: ExportFormat?
    @State private var showingShareSheet = false
    @State private var exportDataToShare: Data?
    @State private var exportFileName: String?
    @State private var exportSubject: String?
    @State private var exportIconSystemName: String = "doc.richtext"
    @State private var exportError: String?
    @State private var geocodingTask: Task<Void, Never>?
    @State private var showingExportFormatPicker = false
    @State private var showingAttachmentPicker = false
    @State private var attachmentError: String?
    @State private var attachments: [SummaryAttachment] = []
    @State private var noteDraft: String = ""
    @State private var isLoadingSupplemental = false
    @State private var noteSaveTask: Task<Void, Never>?
    @State private var showingNoteEditor = false
    @State private var showingTextAttachment = false
    @State private var showingPDFAttachment = false
    @State private var selectedAttachmentName: String = ""
    @State private var selectedAttachmentText: String = ""
    @State private var selectedAttachmentPDFURL: URL?
    @State private var selectedAttachmentGenericURL: URL?

    private enum ExportFormat {
        case pdf
        case rtf

        var fileExtension: String {
            switch self {
            case .pdf: return "pdf"
            case .rtf: return "rtf"
            }
        }

        var displayName: String {
            switch self {
            case .pdf: return "PDF"
            case .rtf: return "RTF"
            }
        }

        var iconSystemName: String {
            switch self {
            case .pdf: return "doc.richtext"
            case .rtf: return "doc.text"
            }
        }
    }

    init(recording: RecordingFile, summaryData: EnhancedSummaryData) {
        self.recording = recording
        self._summaryData = State(initialValue: summaryData)
        self._regenerationPromptID = State(initialValue: Self.regenerationPromptID(for: summaryData))
    }

    /// The summary's own prompt if it still exists; otherwise Default.
    private static func regenerationPromptID(for summary: EnhancedSummaryData) -> String {
        guard let id = summary.promptTemplate?.id,
              SummaryPromptLibrary.prompt(id: id) != nil else {
            return SummaryPrompt.defaultID
        }
        return id
    }

    /// The prompt name the summary was made with, noting a deleted prompt.
    private var summaryPromptDisplayName: String {
        guard let template = summaryData.promptTemplate else {
            return SummaryPromptTemplate.standard.displayName
        }
        return SummaryPromptLibrary.prompt(id: template.id) == nil
            ? "\(template.displayName) (deleted)"
            : template.displayName
    }

    private var isSummaryPromptBetaEnabled: Bool {
        betaFeaturesEnabled && summaryPromptBetaEnabled
    }

    private var isNativeMacSummaryWindow: Bool {
        #if os(macOS)
        if case .modelessWindow = nativeMacPresentationContext {
            return true
        }
        #endif
        return false
    }

    private var summaryNavigationTitle: String {
        guard isNativeMacSummaryWindow else { return "Summary" }

        let recordingName = summaryData.recordingName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = recording.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleName = recordingName.isEmpty ? fallbackName : recordingName
        return titleName.isEmpty ? "Summary" : "\(titleName) — Summary"
    }

    @ViewBuilder
    private var exportToolbarButton: some View {
        Button {
            showingExportFormatPicker = true
        } label: {
            #if os(macOS)
            if isExporting {
                HStack(spacing: 4) {
                    ProgressView()
                        .scaleEffect(0.8)
                    Text(activeExportFormat.map { "Exporting \($0.displayName)..." } ?? "Exporting...")
                }
            } else {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            #else
            if isExporting {
                HStack(spacing: 4) {
                    ProgressView()
                        .scaleEffect(0.8)
                    Text(activeExportFormat.map { "Exporting \($0.displayName)..." } ?? "Exporting...")
                        .font(.caption)
                }
            } else {
                // A plain Label lets iPhone Duo show this as a symbol in its
                // vertical bar.
                Label("Export", systemImage: "square.and.arrow.up")
            }
            #endif
        }
        #if os(macOS)
        .controlSize(.regular)
        #endif
        .disabled(isExporting)
        .accessibilityLabel(activeExportFormat.map { "Exporting \($0.displayName)" } ?? "Export Summary")
        .accessibilityHint("Choose PDF or RTF export format.")
    }

    /// A detail embedded in a list/detail split already sits in its column's
    /// navigation stack, and closing it clears the list's selection.
    @ViewBuilder
    private var navigationContainer: some View {
        if embeddedDetailClose != nil {
            detailContent
        } else {
            NavigationStack {
                detailContent
            }
        }
    }

    /// Closes this summary: clears the split view's selection when embedded,
    /// otherwise dismisses the sheet or window.
    private func close() {
        if let embeddedDetailClose {
            embeddedDetailClose()
        } else {
            dismiss()
        }
    }

    private var detailContent: some View {
            Group {
                #if os(macOS)
                // Native Form can size itself to all rows when hosted in a
                // separate window. List supplies an explicit scrolling
                // viewport while retaining Section styling and semantics.
                List {
                    summarySections
                }
                .listStyle(.inset)
                #else
                if #available(iOS 27.0, *) {
                    // iOS 27 beta can recycle and remeasure variable-height
                    // Form rows while reversing direction, which makes a
                    // long summary jump toward its previous lower position.
                    // Keep the detail content eager on affected OS versions
                    // so the scroll container has stable section geometry.
                    summaryDetailScrollView
                } else {
                    Form {
                        summarySections
                    }
                }
                #endif
            }
            .scrollContentBackground(.hidden)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Summary")
            .nativeMacWindowTitle(summaryNavigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier(BisonNotesAccessibilityID.summaryDetail)
            .toolbar {
                #if os(macOS)
                if isNativeMacSummaryWindow {
                    ToolbarItem(placement: .primaryAction) {
                        exportToolbarButton
                    }
                } else {
                    ToolbarItem(placement: .navigationBarLeading) {
                        exportToolbarButton
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Done") { dismiss() }
                    }
                }
                #else
                if embeddedDetailClose != nil {
                    // The detail column's bar: Export is its main action, and
                    // there is nothing to dismiss.
                    ToolbarItem(placement: .primaryAction) {
                        exportToolbarButton
                    }
                } else {
                    ToolbarItem(placement: .navigationBarLeading) {
                        exportToolbarButton
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        SheetDoneButton { dismiss() }
                    }
                }
                #endif
            }
    }

    var body: some View {
        navigationContainer
        .configurationWarnings(
            showingTranscriptionWarning: .constant(false),
            showingAIWarning: $showingAIWarning,
            onSettingsRequested: {}
        )
        .focusedSceneValue(
            \.summaryExportAction,
            SummaryExportAction(summaryID: summaryData.id) {
                showingExportFormatPicker = true
            }
        )
        .onAppear {
            // Debug summary data being displayed
            AppLog.shared.summarization("SummaryDetailView opened: summary=\(summaryData.summary.count) chars, tasks=\(summaryData.tasks.count), reminders=\(summaryData.reminders.count), titles=\(summaryData.titles.count)", level: .debug)
            if summaryData.summary.isEmpty {
                AppLog.shared.summarization("SummaryDetailView: Summary text is empty", level: .error)
            }

            AppLog.shared.summarization("SummaryDetailView: hasLocationData=\(recording.locationData != nil)", level: .debug)

            refreshSummaryFromCoreData()

            scheduleLocationGeocoding()
            loadSupplementalSummaryData()
        }
        .onDisappear {
            geocodingTask?.cancel()
            geocodingTask = nil
        }
        .onChange(of: processingManager.activeJobs.map { "\($0.id)-\($0.status.displayName)" }) { _, _ in
            // Check if our specific regeneration job completed
            if isRegenerating, let jobId = regeneratingJobId {
                if let job = processingManager.activeJobs.first(where: { $0.id == jobId }) {
                    if job.status.isTerminal {
                        isRegenerating = false
                        regeneratingJobId = nil
                        if job.status == .completed {
                            // Pull the new summary into our local state so the AI Engine /
                            // AI Model fields (and everything else) update immediately —
                            // necessary on layouts where dismiss() doesn't tear the view
                            // down (e.g. iPad split-view detail column).
                            refreshSummaryFromCoreData()
                            // In a split view the refreshed summary stays on
                            // screen; a sheet closes as before.
                            if embeddedDetailClose == nil {
                                dismiss()
                            }
                        } else if job.status.isError {
                            sectionedRetryID = job.offersSectioned ? job.id : nil
                            regenerationError = job.status.errorMessage ?? "Regeneration failed"
                            showingRegenerationAlert = true
                        }
                    }
                }
            }
        }
        .alert("Regeneration Error", isPresented: $showingRegenerationAlert) {
            if let id = sectionedRetryID {
                Button("Continue in Sectioned Mode") { retrySectioned(id) }
            }
            Button("OK", role: .cancel) {
                sectionedRetryID = nil
                regenerationError = nil
            }
        } message: {
            if let error = regenerationError {
                Text(error)
            }
        }
        .alert("Delete Summary", isPresented: $showingDeleteConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                deleteSummary()
            }
        } message: {
            Text("Are you sure you want to delete this summary? Any notes and attached files will also be deleted. This action cannot be undone. The audio file and transcript will remain unchanged.")
        }
        .sheet(isPresented: $showingLocationDetail) {
            if let locationData = recording.locationData {
                LocationDetailView(locationData: locationData)
                    .nativeMacModalSizing(width: 680, height: 620)
                    .nativeMacPresentationContext(.modalSheet)
            }
        }
        .sheet(isPresented: $showingLocationPicker) {
            LocationPickerView(
                onLocationSelected: { location in
                    updateRecordingLocation(location)
                }
            )
            .nativeMacModalSizing(width: 700, height: 620)
            .nativeMacPresentationContext(.modalSheet)
        }
        .sheet(isPresented: $showingShareSheet) {
            Group {
                if let exportData = exportDataToShare,
                   let fileName = exportFileName {
                    ShareSheet(
                        activityItems: [ExportActivityItem(data: exportData, fileName: fileName, iconSystemName: exportIconSystemName)],
                        subject: exportSubject ?? "Summary Export - \(summaryData.recordingName)"
                    )
                    .onDisappear {
                        exportDataToShare = nil
                        exportFileName = nil
                        exportSubject = nil
                    }
                } else {
                    ProgressView()
                        .onAppear {
                            showingShareSheet = false
                        }
                }
            }
            .nativeMacModalSizing(width: 560, height: 440)
        }
        .alert("Export Error", isPresented: .constant(exportError != nil)) {
            Button("OK") {
                exportError = nil
            }
        } message: {
            if let error = exportError {
                Text(error)
            }
        }
        .confirmationDialog("Choose Export Format", isPresented: $showingExportFormatPicker, titleVisibility: .visible) {
            // A recording's location is often the user's home, and a PDF embeds a
            // map of it. Whenever there is one, every format is offered with and
            // without it, so sharing a summary never shares where it was made
            // unless the user chose that.
            if recording.locationData != nil {
                Button {
                    export(format: .pdf, includeLocation: true)
                } label: {
                    Text("PDF – Full summary with location and map")
                }

                Button {
                    export(format: .pdf, includeLocation: false)
                } label: {
                    Text("PDF – Without location")
                }

                Button {
                    export(format: .rtf, includeLocation: true)
                } label: {
                    Text("RTF (Word/Pages) – Editable, with location")
                }

                Button {
                    export(format: .rtf, includeLocation: false)
                } label: {
                    Text("RTF (Word/Pages) – Editable, without location")
                }
            } else {
                Button {
                    export(format: .pdf, includeLocation: false)
                } label: {
                    Text("PDF – Full summary (best for printing & sharing)")
                }

                Button {
                    export(format: .rtf, includeLocation: false)
                } label: {
                    Text("RTF (Word/Pages) – Editable")
                }
            }

            Button("Cancel", role: .cancel) { }
        } message: {
            Text(exportDialogMessage)
        }
        .fileImporter(
            isPresented: $showingAttachmentPicker,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleAttachmentImport(result)
        }
        .sheet(isPresented: $showingTextAttachment) {
            NavigationStack {
                Form {
                    Section {
                        Text(selectedAttachmentText)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Color(.systemGroupedBackground))
                .navigationTitle(selectedAttachmentName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    #if os(macOS)
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", role: .cancel) { showingTextAttachment = false }
                            .keyboardShortcut(.cancelAction)
                    }
                    #else
                    ToolbarItem(placement: .navigationBarTrailing) {
                        SheetDoneButton { showingTextAttachment = false }
                    }
                    #endif
                }
            }
            .nativeMacModalSizing(width: 760, height: 680)
        }
        .sheet(isPresented: $showingPDFAttachment) {
            if let selectedAttachmentPDFURL {
                // SummaryAttachmentPDFView wraps PDFKit which handles its own
                // scrolling natively, so a NavigationStack toolbar is enough.
                NavigationStack {
                    SummaryAttachmentPDFView(url: selectedAttachmentPDFURL)
                        .navigationTitle(selectedAttachmentName)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            #if os(macOS)
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close", role: .cancel) { showingPDFAttachment = false }
                                    .keyboardShortcut(.cancelAction)
                            }
                            #else
                            ToolbarItem(placement: .navigationBarTrailing) {
                                SheetDoneButton { showingPDFAttachment = false }
                            }
                            #endif
                        }
                }
                .nativeMacModalSizing(width: 800, height: 700)
            }
        }
        .sheet(isPresented: $showingNoteEditor) {
            NoteEditorSheet(text: $noteDraft) { draft in
                saveUserNotes(draft)
            }
            .nativeMacModalSizing(width: 680, height: 600)
        }
        .quickLookPreview($selectedAttachmentGenericURL)
        .alert("Attachment Error", isPresented: .constant(attachmentError != nil)) {
            Button("OK") {
                attachmentError = nil
            }
        } message: {
            Text(attachmentError ?? "")
        }
    }

    @ViewBuilder
    private var summarySections: some View {
        Section { locationSection }
        Section { headerSection }
        Section { summarySection }
        Section { tasksSection }
        Section { remindersSection }
        Section { titlesSection }
        Section { attachmentsSection }
        Section { dateTimeEditorSection }
        Section { metadataSection }
        Section { regenerateSection }
    }

    /// iOS 27 workaround for the beta Form remeasurement/jumping regression.
    /// The eager stack is intentionally limited to the summary detail screen;
    /// the native Form remains in use on earlier iOS releases and macOS.
    private var summaryDetailScrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                locationSection
                headerSection
                summarySection
                tasksSection
                remindersSection
                titlesSection
                attachmentsSection
                dateTimeEditorSection
                metadataSection
                regenerateSection
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.visible)
    }

    // MARK: - Geocoding Helpers

    @MainActor
    private func scheduleLocationGeocoding(for locationData: LocationData? = nil) {
        geocodingTask?.cancel()

        let targetLocation = locationData ?? recording.locationData

        guard let targetLocation else {
            locationAddress = nil
            geocodingTask = nil
            return
        }

        geocodingTask = Task { [targetLocation] in
            await resolveLocationAddress(for: targetLocation)
        }
    }

    private func resolveLocationAddress(for locationData: LocationData) async {
        let cacheKey = cacheKey(for: locationData)

        if let cached = await summaryGeocodeCache.entry(for: cacheKey) {
            await applyGeocodeCacheEntry(cached)
            return
        }

        let location = CLLocation(latitude: locationData.latitude, longitude: locationData.longitude)

        do {
            let placemarks = try await CLGeocoder().reverseGeocodeLocation(location)
            if Task.isCancelled { return }

            let address = formattedAddress(from: placemarks.first)
            let entry: SummaryGeocodeCache.Entry = address.map { .address($0) } ?? .empty
            await summaryGeocodeCache.store(entry, for: cacheKey)
            if Task.isCancelled { return }
            await MainActor.run {
                locationAddress = address
            }
        } catch {
            AppLog.shared.summarization("Reverse geocoding failed: \(error.localizedDescription)", level: .error)
            await summaryGeocodeCache.store(.empty, for: cacheKey)
            if Task.isCancelled { return }
            await MainActor.run {
                locationAddress = nil
            }
        }
    }

    private func cacheKey(for locationData: LocationData) -> String {
        let safeLatitude = locationData.latitude.isFinite && !locationData.latitude.isNaN ? locationData.latitude : 0.0
        let safeLongitude = locationData.longitude.isFinite && !locationData.longitude.isNaN ? locationData.longitude : 0.0
        return String(format: "%.3f,%.3f", safeLatitude, safeLongitude)
    }

    private func formattedAddress(from placemark: CLPlacemark?) -> String? {
        guard let placemark else { return nil }

        var components: [String] = []
        if let locality = placemark.locality {
            components.append(locality)
        }
        if let administrativeArea = placemark.administrativeArea {
            components.append(administrativeArea)
        }
        if let country = placemark.country, country != "United States" {
            components.append(country)
        }

        let formatted = components.joined(separator: ", ")
        return formatted.isEmpty ? nil : formatted
    }

    private func applyGeocodeCacheEntry(_ entry: SummaryGeocodeCache.Entry) async {
        switch entry {
        case .address(let value):
            await MainActor.run {
                locationAddress = value
            }
        case .empty:
            await MainActor.run {
                locationAddress = nil
            }
        }
    }

    // MARK: - Location Section

    private var locationSection: some View {
        Group {
            if let locationData = recording.locationData {
                // Existing location - show map
                VStack(spacing: 0) {
                    GeometryReader { geometry in
                        if geometry.size.width > 0 && geometry.size.height > 0 {
                            StaticLocationMapView(
                                summaryId: summaryData.id,
                                locationData: locationData,
                                size: geometry.size
                            )
                        } else {
                            Color.clear
                        }
                    }
                    .frame(height: 250)
                    .clipped()

                    // Location info bar below map
                    HStack {
                        Image(systemName: "location.fill")
                            .font(.subheadline)
                            .foregroundColor(.orange)

                        VStack(alignment: .leading, spacing: 2) {
                            if let address = locationAddress, !address.isEmpty {
                                Text(address)
                                    .font(.subheadline)
                                    .fontWeight(.medium)
                                    .foregroundColor(.primary)
                            } else {
                                Text("Recording Location")
                                    .font(.subheadline)
                                    .fontWeight(.medium)
                                    .foregroundColor(.primary)
                            }

                            Text(locationData.coordinateString)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()

                        // Edit location button
                        Button(action: {
                            showingLocationPicker = true
                        }) {
                            Image(systemName: "pencil.circle.fill")
                                .font(.title3)
                                .foregroundColor(.green)
                        }
                        .disabled(isUpdatingLocation)
                        .accessibilityLabel("Edit Recording Location")

                        // Button to open full map view
                        Button(action: {
                            #if os(macOS)
                            if let locationData = recording.locationData {
                                openWindow(id: NativeWindowID.location, value: locationData)
                            }
                            #else
                            showingLocationDetail = true
                            #endif
                        }) {
                            Image(systemName: "arrow.up.right.circle.fill")
                                .font(.title3)
                                .foregroundColor(.accentColor)
                        }
                        .accessibilityLabel("Open Recording Location Map")
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 12)
                    .background(Color(.secondarySystemGroupedBackground))
                }
            } else {
                // No location - show add location option
                VStack(spacing: 12) {
                    HStack {
                        Image(systemName: "location.slash")
                            .font(.title2)
                            .foregroundColor(.gray)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("No Location Set")
                                .font(.headline)
                                .foregroundColor(.primary)

                            Text("Add a location to remember where this recording was made")
                                .font(.caption)
                                .foregroundColor(.primary)
                                .multilineTextAlignment(.leading)
                        }

                        Spacer()
                    }

                    Button(action: {
                        showingLocationPicker = true
                    }) {
                        HStack {
                            if isUpdatingLocation {
                                ProgressView()
                                    .scaleEffect(0.8)
                            } else {
                                Image(systemName: "location.circle.fill")
                            }
                            Text(isUpdatingLocation ? "Adding..." : "Add Location")
                        }
                        .font(.body)
                        .fontWeight(.medium)
                        .foregroundColor(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(isUpdatingLocation ? Color.gray : Color.bisonPrimaryAction)
                        .cornerRadius(8)
                    }
                    .disabled(isUpdatingLocation)
                    .accessibilityLabel(isUpdatingLocation ? "Adding Location" : "Add Location")
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground).opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
        }
    }

    // MARK: - Header Section

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Recording name
            Text(recording.name)
                .font(.title2)
                .fontWeight(.bold)
                .foregroundColor(.primary)
                .accessibilityAddTraits(.isHeader)

            // Prominent date/time display
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "calendar.circle.fill")
                        .font(.title3)
                        .foregroundColor(.bisonActionForeground)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Recording Date & Time")
                            .font(.caption)
                            .foregroundColor(.primary)
                            .fontWeight(.medium)

                        Text(formatFullDateTime(summaryData.recordingDate))
                            .font(.body)
                            .fontWeight(.medium)
                            .foregroundColor(.primary)
                    }

                    Spacer()

                    // Custom date indicator (we'll implement this later)
                    if isCustomDate {
                        Text("Custom")
                            .font(.caption2)
                            .fontWeight(.medium)
                            .foregroundColor(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.1))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 12)
                .background(Color(.secondarySystemGroupedBackground).opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Recording Date and Time")
                .accessibilityValue(
                    "\(formatFullDateTime(summaryData.recordingDate))\(isCustomDate ? ", custom" : "")"
                )
            }

            // Duration info
            HStack {
                Image(systemName: "clock")
                    .font(.caption)
                    .foregroundColor(.primary)
                Text("Duration: \(recording.durationString)")
                    .font(.caption)
                    .foregroundColor(.primary)

                Spacer()
            }
        }
    }

    // MARK: - Metadata Section

    private var metadataSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "info.circle")
                    .foregroundColor(.bisonActionForeground)
                Text("Metadata")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.bottom, 8)

            VStack(alignment: .leading, spacing: 12) {
                metadataRow(title: "AI Engine", value: summaryData.aiEngine, icon: "cpu")
                metadataRow(title: "AI Model", value: summaryData.aiModel, icon: "brain.head.profile")
                if isSummaryPromptBetaEnabled {
                    metadataRow(
                        title: "Summary Prompt",
                        value: summaryPromptDisplayName,
                        icon: "text.bubble"
                    )
                }
                metadataRow(title: "Generation Time", value: formatDate(summaryData.generatedAt), icon: "clock.arrow.circlepath")
                metadataRow(title: "Content Type", value: summaryData.contentTypeLabel, icon: "doc.text")
                metadataRow(title: "Word Count", value: "\(summaryData.wordCount) words", icon: "text.word.spacing")
                metadataRow(title: "Summary Length", value: summaryData.formattedSummaryLength, icon: "chart.bar.fill")
                metadataRow(title: "Audio Length", value: recording.durationString, icon: "waveform")
                metadataRow(title: "Processing Time", value: formattedProcessingTime(summaryData.processingTime), icon: "timer")
            }
        }
    }

    private func metadataRow(title: String, value: String, icon: String, valueColor: Color = .primary) -> some View {
        HStack {
            Image(systemName: icon)
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(width: 20)

            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)

            Spacer()

            Text(value)
                .font(.caption)
                .foregroundColor(valueColor)
                .fontWeight(.medium)
        }
    }

    // MARK: - Summary Section

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "text.quote")
                    .foregroundColor(.accentColor)
                Text("Summary")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.bottom, 8)

            AITextView(text: summaryData.summary, aiService: AIService.from(aiEngine: summaryData.aiEngine, aiModel: summaryData.aiModel))
                .font(.body)
                .lineSpacing(4)
                .padding(.top, 4)
                .textSelection(.enabled)
        }
    }

    // MARK: - Tasks Section

    private var tasksSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "checklist")
                    .foregroundColor(.green)
                Text("Tasks")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if summaryData.tasks.count > 0 {
                    Text("(\(summaryData.tasks.count))")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(.bottom, 8)

            if summaryData.tasks.isEmpty {
                emptyStateView(message: "No tasks found", icon: "checkmark.circle")
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(summaryData.tasks, id: \.id) { task in
                        EnhancedTaskRowView(task: task, recordingName: summaryData.recordingName)
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: - Reminders Section

    private var remindersSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "bell")
                    .foregroundColor(.orange)
                Text("Reminders")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if summaryData.reminders.count > 0 {
                    Text("(\(summaryData.reminders.count))")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(.bottom, 8)

            if summaryData.reminders.isEmpty {
                emptyStateView(message: "No reminders found", icon: "bell.slash")
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(summaryData.reminders, id: \.id) { reminder in
                        EnhancedReminderRowView(reminder: reminder, recordingName: summaryData.recordingName)
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: - Titles Section

    private var titlesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "text.quote")
                    .foregroundColor(Color.purple)
                Text("Titles")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if summaryData.titles.count > 0 {
                    Text("(\(summaryData.titles.count))")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                Spacer()

                // Button to show title selector
                Button(action: {
                    showingTitleSelector = true
                }) {
                    Text("Change Title")
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .disabled(isUpdatingRecordingName)
                .accessibilityLabel("Change Recording Title")
            }
            .padding(.bottom, 8)

            // Current recording name display
            VStack(alignment: .leading, spacing: 4) {
                Text("Current Title")
                    .font(.caption)
                    .foregroundColor(.secondary)
                HStack {
                    Text(summaryData.recordingName)
                        .font(.body)
                        .fontWeight(.medium)
                        .foregroundColor(.primary)

                    if isUpdatingRecordingName {
                        ProgressView()
                            .scaleEffect(0.6)
                    }

                    Spacer()
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 8)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            if summaryData.titles.isEmpty {
                emptyStateView(message: "No alternative titles found", icon: "text.quote")
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Alternative Titles")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(summaryData.titles, id: \.id) { title in
                            SelectableTitleRowView(
                                title: title,
                                isCurrentTitle: title.text == summaryData.recordingName,
                                onSelect: { selectedTitle in
                                    updateRecordingName(to: selectedTitle.text)
                                },
                                onEdit: { titleToEdit in
                                    editingTitle = titleToEdit
                                    customTitleText = titleToEdit.text
                                }
                            )
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
        .sheet(isPresented: $showingTitleSelector) {
            TitleSelectorView(
                titles: summaryData.titles,
                currentTitle: summaryData.recordingName,
                onTitleSelected: { newTitle in
                    updateRecordingName(to: newTitle)
                },
                onCustomTitle: { customTitle in
                    updateRecordingName(to: customTitle)
                }
            )
            .nativeMacModalSizing(width: 620, height: 560)
        }
        .alert("Edit Title", isPresented: Binding(
            get: { editingTitle != nil },
            set: { if !$0 { editingTitle = nil } }
        )) {
            TextField("Title", text: $customTitleText)
            Button("Cancel", role: .cancel) { editingTitle = nil }
            Button("Apply") {
                updateRecordingName(to: customTitleText)
                editingTitle = nil
            }
        }
    }

    // MARK: - Attachments Section

    private var attachmentsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "paperclip")
                    .foregroundColor(.accentColor)
                Text("Attachments & Notes")
                    .font(.headline)
                Spacer()
                Button {
                    showingAttachmentPicker = true
                } label: {
                    Label("Attach File", systemImage: "plus.circle")
                        .font(.caption)
                }
            }

            if noteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    showingNoteEditor = true
                } label: {
                    Label("Add Note", systemImage: "note.text.badge.plus")
                        .font(.subheadline)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: "note.text")
                            .foregroundColor(.secondary)
                        Text("Note")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                        Spacer()
                        Button("Edit") {
                            showingNoteEditor = true
                        }
                        .font(.caption)
                        .accessibilityLabel("Edit Note")
                    }

                    Text(noteDraft)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .onTapGesture {
                            showingNoteEditor = true
                        }
                }
            }

            if attachments.isEmpty {
                emptyStateView(message: "No attachments yet", icon: "paperclip")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(attachments, id: \.id) { attachment in
                        HStack(spacing: 10) {
                            Image(systemName: iconName(for: attachment))
                                .foregroundColor(.secondary)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(attachment.fileName)
                                    .font(.subheadline)
                                    .lineLimit(2)

                                Text(ByteCountFormatter.string(fromByteCount: attachment.fileSize, countStyle: .file))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()

                            Button("Open") {
                                openAttachment(attachment)
                            }
                            .font(.caption)
                            .accessibilityLabel("Open attachment \(attachment.fileName)")

                            Button(role: .destructive) {
                                removeAttachment(attachment)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove attachment \(attachment.fileName)")
                        }
                        .padding(10)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
    }

    // MARK: - Date/Time Editor Section

    private var dateTimeEditorSection: some View {
        VStack(spacing: 16) {
            Divider()
                .padding(.horizontal)

            VStack(spacing: 12) {
                HStack {
                    Image(systemName: "calendar.badge.clock")
                        .foregroundColor(.bisonActionForeground)
                    Text("Recording Date & Time")
                        .font(.headline)
                    Spacer()
                }

                Text("Set a custom date and time for this recording")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                Button(action: {
                    // Initialize the editing dates with current recording date
                    editingDate = summaryData.recordingDate
                    editingTime = summaryData.recordingDate
                    showingDateEditor = true
                }) {
                    HStack {
                        if isUpdatingDate {
                            ProgressView()
                                .scaleEffect(0.8)
                        } else {
                            Image(systemName: "calendar.circle")
                        }
                        Text(isUpdatingDate ? "Updating..." : "Set Custom Date & Time")
                    }
                    .font(.body)
                    .fontWeight(.medium)
                    .foregroundColor(.white)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .background(isUpdatingDate ? Color.gray : Color.bisonPrimaryAction)
                    .cornerRadius(10)
                }
                .disabled(isUpdatingDate)
                .accessibilityLabel(isUpdatingDate ? "Updating Date and Time" : "Set Custom Date and Time")
            }
        }
        .sheet(isPresented: $showingDateEditor) {
            DateTimeEditorView(
                currentDate: summaryData.recordingDate,
                onDateTimeSelected: { newDateTime in
                    updateRecordingDateTime(to: newDateTime)
                }
            )
            .nativeMacModalSizing(width: 560, height: 500)
        }
    }

    // MARK: - Regenerate Section

    private var regenerateSection: some View {
        VStack(spacing: 16) {
            Divider()
                .padding(.horizontal)

            VStack(spacing: 12) {
                Text("Need a different summary?")
                    .font(.headline)
                    .foregroundColor(.primary)

                Text("Regenerate this summary with the current AI engine settings")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                if !transcriptIsShownAsIs,
                   (UserDefaults.standard.string(forKey: "SelectedAIEngine") ?? AIEngineType.mlxSwift.rawValue)
                    == AIEngineType.mlxSwift.rawValue {
                    MLXModePicker(selection: $regenerationMode)
                        .padding(.horizontal)
                        .disabled(isRegenerating)
                }

                if isSummaryPromptBetaEnabled {
                    if transcriptIsShownAsIs {
                        Text("Transcripts of \(SummaryManager.shownAsIsWordLimit) words or fewer are shown as-is, so there's no Summary Prompt to choose.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal)
                    } else {
                        SummaryTemplatePicker(promptID: $regenerationPromptID)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal)
                            .disabled(isRegenerating)
                    }
                }

                Button(action: {
                    // Check if AI engine is configured before allowing regeneration
                    if !ConfigurationWarningHelper.isAIEngineConfigured() {
                        showingAIWarning = true
                        return
                    }

                    regenerateSummary()
                }) {
                    HStack {
                        if isRegenerating {
                            ProgressView()
                                .scaleEffect(0.8)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(isRegenerating ? "Regenerating..." : "Regenerate Summary")
                    }
                    .font(.body)
                    .fontWeight(.medium)
                    .foregroundColor(.white)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .background(isRegenerating ? Color.gray : Color.orange)
                    .cornerRadius(10)
                }
                .buttonStyle(.borderless)
                .disabled(isRegenerating)
                .accessibilityLabel(isRegenerating ? "Regenerating Summary" : "Regenerate Summary")
            }

            // Location Editor Section
            locationEditorSection

            // Delete Section
            deleteSection
        }
    }

    // MARK: - Location Editor Section

    private var locationEditorSection: some View {
        VStack(spacing: 16) {
            Divider()
                .padding(.horizontal)

            VStack(spacing: 12) {
                HStack {
                    Image(systemName: "location.circle.fill")
                        .foregroundColor(.green)
                    Text("Recording Location")
                        .font(.headline)
                    Spacer()
                }

                if let locationData = recording.locationData {
                    // Show current location with edit option
                    VStack(spacing: 8) {
                        Text("Current location set")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        if let address = locationAddress, !address.isEmpty {
                            Text(address)
                                .font(.body)
                                .fontWeight(.medium)
                                .foregroundColor(.primary)
                                .multilineTextAlignment(.center)
                        } else {
                            Text("Location: \(locationData.coordinateString)")
                                .font(.body)
                                .fontWeight(.medium)
                                .foregroundColor(.primary)
                                .multilineTextAlignment(.center)
                        }

                        Button(action: {
                            showingLocationPicker = true
                        }) {
                            HStack {
                                if isUpdatingLocation {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                } else {
                                    Image(systemName: "pencil.circle")
                                }
                                Text(isUpdatingLocation ? "Updating..." : "Edit Location")
                            }
                            .font(.body)
                            .fontWeight(.medium)
                            .foregroundColor(.white)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 12)
                            .background(isUpdatingLocation ? Color.gray : Color.green)
                            .cornerRadius(10)
                        }
                        .buttonStyle(.borderless)
                        .disabled(isUpdatingLocation)
                        .accessibilityLabel(isUpdatingLocation ? "Updating Location" : "Edit Location")
                    }
                } else {
                    // Show add location option
                    VStack(spacing: 8) {
                        Text("No location set for this recording")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)

                        Button(action: {
                            showingLocationPicker = true
                        }) {
                            HStack {
                                if isUpdatingLocation {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                } else {
                                    Image(systemName: "location.circle.fill")
                                }
                                Text(isUpdatingLocation ? "Adding..." : "Add Location")
                            }
                            .font(.body)
                            .fontWeight(.medium)
                            .foregroundColor(.white)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 12)
                            .background(isUpdatingLocation ? Color.gray : Color.green)
                            .cornerRadius(10)
                        }
                        .buttonStyle(.borderless)
                        .disabled(isUpdatingLocation)
                        .accessibilityLabel(isUpdatingLocation ? "Adding Location" : "Add Location")
                    }
                }
            }
        }
    }

    // MARK: - Delete Section

    private var deleteSection: some View {
        VStack(spacing: 12) {
            Divider()
                .padding(.horizontal)

            VStack(spacing: 8) {
                Text("Delete Summary")
                    .font(.headline)
                    .foregroundColor(.primary)

                Text("Remove this summary while keeping the audio file and transcript")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                Button(action: {
                    showingDeleteConfirmation = true
                }) {
                    HStack {
                        Image(systemName: "trash")
                        Text("Delete")
                    }
                    .font(.body)
                    .fontWeight(.medium)
                    .foregroundColor(.white)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .background(Color.red)
                    .cornerRadius(10)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete Summary for \(summaryData.recordingName)")
                .accessibilityHint("Deletes this summary and related notes while keeping the audio and transcript.")
            }
        }
    }

    // MARK: - Delete Logic

    private func deleteSummary() {
        AppLog.shared.summarization("Deleting summary ID: \(summaryData.id)", level: .debug)

        Task {
            do {
                // Delete the summary locally and from iCloud
                try await appCoordinator.deleteSummary(id: summaryData.id)
                AppLog.shared.summarization("Summary deleted from Core Data")

                // If this was a preserved summary, also remove the now-empty recording anchor
                if let recordingId = summaryData.recordingId,
                   let recording = try appCoordinator.coreDataManager.fetchRecording(id: recordingId) {
                    let hadNoURL = (recording.recordingURL == nil)
                    let hadNoTranscript = (recording.transcript == nil && recording.transcriptId == nil)
                    if hadNoURL && hadNoTranscript {
                        // Safe to delete the anchor recording entry
                        try appCoordinator.deleteRecording(id: recordingId)
                        AppLog.shared.summarization("Deleted empty anchor recording entry after summary deletion", level: .debug)
                    }
                } else {
                    AppLog.shared.summarization("Recording no longer exists (orphaned summary) - skipping recording update", level: .debug)
                }

                // Notify parent views to refresh
                NotificationCenter.default.post(name: NSNotification.Name("SummaryDeleted"), object: nil)
                appCoordinator.objectWillChange.send()

                AppLog.shared.summarization("Summary deletion completed")
                close()

            } catch {
                AppLog.shared.summarization("Failed to delete summary: \(error)", level: .error)
                regenerationError = "Failed to delete summary: \(error.localizedDescription)"
                showingRegenerationAlert = true
            }
        }
    }

    // MARK: - Summary Refresh

    /// Reloads `summaryData` from Core Data so the displayed metadata
    /// (AI Engine, AI Model, timestamps, etc.) reflects the latest stored
    /// summary. Called both onAppear and right after a regeneration job
    /// completes — the latter handles iPad split-view layouts where
    /// `dismiss()` may not actually tear the view down.
    private func refreshSummaryFromCoreData() {
        guard let recordingEntry = appCoordinator.getRecording(url: recording.url),
              let recordingId = recordingEntry.id,
              let completeData = appCoordinator.getCompleteRecordingData(id: recordingId) else {
            return
        }
        // The transcript can change (an edit, a re-run) without a new summary.
        transcriptIsShownAsIs = completeData.transcript.map {
            SummaryManager.isShownAsIs($0.textForSummarization)
        } ?? false
        guard let latestSummary = completeData.summary else {
            return
        }
        if latestSummary.id != summaryData.id {
            AppLog.shared.summarization("Refreshing summary from Core Data, new length: \(latestSummary.summary.count) chars, new model: \(latestSummary.aiModel)", level: .debug)
            summaryData = latestSummary
            regenerationPromptID = Self.regenerationPromptID(for: latestSummary)
        }
    }

    // MARK: - Regeneration Logic

    private func regenerateSummary() {
        guard !isRegenerating else { return }

        isRegenerating = true

        let selectedEngine = UserDefaults.standard.string(forKey: "SelectedAIEngine") ?? AIEngineType.mlxSwift.rawValue
        let selectedModel = UserDefaults.standard.string(forKey: "SelectedAIModel")
        let oldSummaryId = summaryData.id
        let recordingURL = summaryData.recordingURL
        let recordingName = summaryData.recordingName
        // With the beta off the job keeps today's behavior (no template).
        let promptTemplate = isSummaryPromptBetaEnabled
            ? SummaryPromptLibrary.prompt(id: regenerationPromptID).map(SummaryPromptTemplate.init(prompt:)) ?? .standard
            : nil

        AppLog.shared.summarization("Queueing summary regeneration", level: .debug)

        Task {
            do {
                let jobId = try await BackgroundProcessingManager.shared.startSummarizationJob(
                    recordingURL: recordingURL,
                    recordingName: recordingName,
                    engine: selectedEngine,
                    modelName: selectedModel,
                    replacingSummaryId: oldSummaryId,
                    promptTemplate: promptTemplate, processingMode: regenerationMode
                )
                await MainActor.run {
                    regeneratingJobId = jobId
                }
                AppLog.shared.summarization("Summary regeneration job queued (jobId=\(jobId))")
            } catch {
                AppLog.shared.summarization("Failed to queue regeneration job: \(error)", level: .error)
                await MainActor.run {
                    regenerationError = "Failed to start regeneration: \(error.localizedDescription)"
                    showingRegenerationAlert = true
                    isRegenerating = false
                }
            }
        }
    }

    // MARK: - Helper Views

    private func retrySectioned(_ id: UUID) {
        sectionedRetryID = nil
        regenerationError = nil
        regeneratingJobId = id
        isRegenerating = true
        Task {
            do {
                try await processingManager.retryLocalSummary(id: id, withoutThinking: true, sectioned: true)
                regenerationMode = .sectioned
            } catch {
                isRegenerating = false
                regeneratingJobId = nil
                regenerationError = error.localizedDescription
                showingRegenerationAlert = true
            }
        }
    }

    private func emptyStateView(message: String, icon: String) -> some View {
        HStack {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(.secondary)

            Text(message)
                .font(.body)
                .foregroundColor(.secondary)
                .italic()
        }
        .padding(.top, 4)
    }

    private func formatDate(_ date: Date) -> String {
        return UserPreferences.shared.formatShortDateTime(date)
    }

    private func formatFullDateTime(_ date: Date) -> String {
        return UserPreferences.shared.formatFullDateTime(date)
    }

    private func formattedProcessingTime(_ time: TimeInterval) -> String {
        if time < 60 {
            return String(format: "%.1fs", time)
        } else {
            let minutes = Int(time) / 60
            let seconds = Int(time) % 60
            return String(format: "%dm %ds", minutes, seconds)
        }
    }

    // TODO: Implement custom date detection once Core Data field is added
    private var isCustomDate: Bool {
        // For now, return false. This will be implemented when we add dateSource to Core Data
        return false
    }

    // MARK: - Title Management

    private func updateRecordingName(to newName: String) {
        guard !isUpdatingRecordingName,
              let recordingId = summaryData.recordingId,
              newName != summaryData.recordingName,
              !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        isUpdatingRecordingName = true

        Task {
            do {
                // Update the recording name in Core Data
                try appCoordinator.coreDataManager.updateRecordingName(
                    for: recordingId,
                    newName: newName.trimmingCharacters(in: .whitespacesAndNewlines)
                )

                await MainActor.run {
                    // Update local state
                    let updatedSummaryData = EnhancedSummaryData(
                        id: summaryData.id,
                        recordingId: summaryData.recordingId ?? recordingId,
                        transcriptId: summaryData.transcriptId,
                        recordingURL: summaryData.recordingURL,
                        recordingName: newName.trimmingCharacters(in: .whitespacesAndNewlines),
                        recordingDate: summaryData.recordingDate,
                        summary: summaryData.summary,
                        tasks: summaryData.tasks,
                        reminders: summaryData.reminders,
                        titles: summaryData.titles,
                        attachments: attachments,
                        userNotes: noteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : noteDraft,
                        contentType: summaryData.contentType,
                        aiEngine: summaryData.aiEngine,
                        aiModel: summaryData.aiModel,
                        promptTemplate: summaryData.promptTemplate,
                        originalLength: summaryData.originalLength,
                        processingTime: summaryData.processingTime,
                        generatedAt: summaryData.generatedAt,
                        version: summaryData.version,
                        wordCount: summaryData.wordCount,
                        compressionRatio: summaryData.compressionRatio,
                        confidence: summaryData.confidence
                    )

                    summaryData = updatedSummaryData
                    isUpdatingRecordingName = false

                    // Post notification to refresh other views
                    NotificationCenter.default.post(
                        name: NSNotification.Name("RecordingRenamed"),
                        object: nil,
                        userInfo: ["recordingId": recordingId, "newName": newName]
                    )

                    AppLog.shared.summarization("Successfully updated recording name")
                }
            } catch {
                await MainActor.run {
                    isUpdatingRecordingName = false
                    regenerationError = "Failed to update title: \(error.localizedDescription)"
                    showingRegenerationAlert = true
                }
                AppLog.shared.summarization("Failed to update recording name: \(error)", level: .error)
            }
        }
    }

    // MARK: - Date/Time Management

    private func updateRecordingDateTime(to newDateTime: Date) {
        guard !isUpdatingDate,
              let recordingId = summaryData.recordingId,
              newDateTime != summaryData.recordingDate else {
            return
        }

        isUpdatingDate = true

        Task {
            do {
                // Update the recording date in Core Data
                try await updateRecordingDateInCoreData(recordingId: recordingId, newDate: newDateTime)

                await MainActor.run {
                    // Update local state
                    let updatedSummaryData = EnhancedSummaryData(
                        id: summaryData.id,
                        recordingId: summaryData.recordingId ?? recordingId,
                        transcriptId: summaryData.transcriptId,
                        recordingURL: summaryData.recordingURL,
                        recordingName: summaryData.recordingName,
                        recordingDate: newDateTime, // Updated date
                        summary: summaryData.summary,
                        tasks: summaryData.tasks,
                        reminders: summaryData.reminders,
                        titles: summaryData.titles,
                        attachments: attachments,
                        userNotes: noteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : noteDraft,
                        contentType: summaryData.contentType,
                        aiEngine: summaryData.aiEngine,
                        aiModel: summaryData.aiModel,
                        promptTemplate: summaryData.promptTemplate,
                        originalLength: summaryData.originalLength,
                        processingTime: summaryData.processingTime,
                        generatedAt: summaryData.generatedAt,
                        version: summaryData.version,
                        wordCount: summaryData.wordCount,
                        compressionRatio: summaryData.compressionRatio,
                        confidence: summaryData.confidence
                    )

                    summaryData = updatedSummaryData
                    isUpdatingDate = false

                    // Post notification to refresh other views
                    NotificationCenter.default.post(
                        name: NSNotification.Name("RecordingDateUpdated"),
                        object: nil,
                        userInfo: ["recordingId": recordingId, "newDate": newDateTime]
                    )

                    AppLog.shared.summarization("Successfully updated recording date")
                }
            } catch {
                await MainActor.run {
                    isUpdatingDate = false
                    regenerationError = "Failed to update date: \(error.localizedDescription)"
                    showingRegenerationAlert = true
                }
                AppLog.shared.summarization("Failed to update recording date: \(error)", level: .error)
            }
        }
    }

    private func updateRecordingDateInCoreData(recordingId: UUID, newDate: Date) async throws {
        // For now, we'll use a simple approach - later we'll add the dateSource field
        guard let recording = try appCoordinator.coreDataManager.fetchRecording(id: recordingId) else {
            throw NSError(domain: "CoreDataManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "Recording not found"])
        }

        recording.recordingDate = newDate
        recording.lastModified = Date()

        try appCoordinator.coreDataManager.saveContext()
    }

    // MARK: - Location Management

    private func updateRecordingLocation(_ locationData: LocationData) {
        guard !isUpdatingLocation,
              let recordingId = summaryData.recordingId else {
            return
        }

        isUpdatingLocation = true

        Task {
            do {
                // Update the recording location in Core Data
                try await updateRecordingLocationInCoreData(recordingId: recordingId, locationData: locationData)

                await MainActor.run {
                    isUpdatingLocation = false
                    locationAddress = locationData.displayLocation
                    scheduleLocationGeocoding(for: locationData)

                    // Post notification to refresh other views
                    NotificationCenter.default.post(
                        name: NSNotification.Name("RecordingLocationUpdated"),
                        object: nil,
                        userInfo: ["recordingId": recordingId, "location": locationData]
                    )

                    AppLog.shared.summarization("Successfully added location")
                }
            } catch {
                await MainActor.run {
                    isUpdatingLocation = false
                    regenerationError = "Failed to add location: \(error.localizedDescription)"
                    showingRegenerationAlert = true
                }
                AppLog.shared.summarization("Failed to update recording location: \(error)", level: .error)
            }
        }
    }

    private func updateRecordingLocationInCoreData(recordingId: UUID, locationData: LocationData) async throws {
        guard let recording = try appCoordinator.coreDataManager.fetchRecording(id: recordingId) else {
            throw NSError(domain: "CoreDataManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "Recording not found"])
        }

        // Update location fields
        recording.locationLatitude = locationData.latitude
        recording.locationLongitude = locationData.longitude
        recording.locationTimestamp = locationData.timestamp
        recording.locationAccuracy = locationData.accuracy ?? 0.0
        recording.locationAddress = locationData.address
        recording.lastModified = Date()

        try appCoordinator.coreDataManager.saveContext()
    }

    // MARK: - Attachments / Notes

    private func loadSupplementalSummaryData() {
        isLoadingSupplemental = true
        defer { isLoadingSupplemental = false }
        let supplemental = SummaryAttachmentStore.shared.load(for: summaryData.id)
        attachments = supplemental.attachments
        noteDraft = supplemental.userNotes ?? ""
        summaryData = rebuildSummaryData(userNotes: supplemental.userNotes, attachments: supplemental.attachments)
    }

    private func saveUserNotes(_ draft: String) -> Bool {
        do {
            try SummaryAttachmentStore.shared.saveUserNotes(draft, summaryId: summaryData.id)
            summaryData = rebuildSummaryData(userNotes: draft, attachments: attachments)
            return true
        } catch {
            attachmentError = "Unable to save notes: \(error.localizedDescription)"
            return false
        }
    }

    private func handleAttachmentImport(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard !urls.isEmpty else { return }

            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed {
                        url.stopAccessingSecurityScopedResource()
                    }
                }

                let attachment = try SummaryAttachmentStore.shared.addAttachment(from: url, summaryId: summaryData.id)
                attachments.insert(attachment, at: 0)
            }

            summaryData = rebuildSummaryData(userNotes: noteDraft, attachments: attachments)
        } catch {
            attachmentError = "Unable to attach file: \(error.localizedDescription)"
        }
    }

    private func removeAttachment(_ attachment: SummaryAttachment) {
        do {
            try SummaryAttachmentStore.shared.removeAttachment(attachment, summaryId: summaryData.id)
            attachments.removeAll { $0.id == attachment.id }
            summaryData = rebuildSummaryData(userNotes: noteDraft, attachments: attachments)
        } catch {
            attachmentError = "Unable to remove attachment: \(error.localizedDescription)"
        }
    }

    private func openAttachment(_ attachment: SummaryAttachment) {
        let url = SummaryAttachmentStore.shared.fileURL(for: attachment, summaryId: summaryData.id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            attachmentError = "Attachment file no longer exists."
            return
        }

        let ext = url.pathExtension.lowercased()
        if ext == "pdf" {
            selectedAttachmentName = attachment.fileName
            selectedAttachmentPDFURL = url
            showingPDFAttachment = true
            return
        }

        let textBasedExtensions: Set<String> = ["txt", "md", "markdown", "csv", "json", "log", "xml", "yaml", "yml"]
        if textBasedExtensions.contains(ext) {
            selectedAttachmentName = attachment.fileName
            Task.detached {
                guard let data = try? Data(contentsOf: url),
                      let text = String(data: data, encoding: .utf8) else { return }
                await MainActor.run {
                    selectedAttachmentText = text
                    showingTextAttachment = true
                }
            }
            return
        }

        // Fallback: use QuickLook which can open any file type within the app sandbox.
        selectedAttachmentGenericURL = url
    }

    private func iconName(for attachment: SummaryAttachment) -> String {
        let ext = (attachment.fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf":
            return "doc.richtext"
        case "txt", "md", "markdown", "csv", "json":
            return "doc.text"
        case "doc", "docx":
            return "doc"
        case "jpg", "jpeg", "png", "heic", "gif":
            return "photo"
        default:
            return "doc"
        }
    }

    private func rebuildSummaryData(userNotes: String?, attachments: [SummaryAttachment]) -> EnhancedSummaryData {
        let normalizedNotes = userNotes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true ? nil : userNotes

        return EnhancedSummaryData(
            id: summaryData.id,
            recordingId: summaryData.recordingId,
            transcriptId: summaryData.transcriptId,
            recordingURL: summaryData.recordingURL,
            recordingName: summaryData.recordingName,
            recordingDate: summaryData.recordingDate,
            summary: summaryData.summary,
            tasks: summaryData.tasks,
            reminders: summaryData.reminders,
            titles: summaryData.titles,
            attachments: attachments,
            userNotes: normalizedNotes,
            contentType: summaryData.contentType,
            aiEngine: summaryData.aiEngine,
            aiModel: summaryData.aiModel,
            promptTemplate: summaryData.promptTemplate,
            originalLength: summaryData.originalLength,
            processingTime: summaryData.processingTime,
            generatedAt: summaryData.generatedAt,
            version: summaryData.version,
            wordCount: summaryData.wordCount,
            compressionRatio: summaryData.compressionRatio,
            confidence: summaryData.confidence
        )
    }

    // MARK: - Export Functions

    /// Names the place a with-location export would include, so the choice is
    /// made knowing what gets shared.
    private var exportDialogMessage: String {
        let base = "Export includes summary, tasks, reminders, and processing details."
        guard let locationData = recording.locationData else { return base }
        let place = locationAddress ?? locationData.address ?? locationData.coordinateString
        return base + " \"With location\" also includes \(place)" + " and, in a PDF, a map of it."
    }

    private func export(format: ExportFormat, includeLocation: Bool) {
        guard !isExporting else { return }

        isExporting = true
        activeExportFormat = format
        exportDataToShare = nil
        exportFileName = nil
        exportSubject = nil
        exportIconSystemName = format.iconSystemName

        Task { @MainActor in
            do {
                AppLog.shared.summarization("Starting \(format.displayName) export", level: .debug)

                let exportData: Data
                switch format {
                case .pdf:
                    exportData = try await PDFExportService.shared.generatePDF(
                        summaryData: summaryData,
                        locationData: includeLocation ? recording.locationData : nil,
                        locationAddress: includeLocation ? locationAddress : nil
                    )
                case .rtf:
                    exportData = try RTFExportService.shared.generateDocument(
                        summaryData: summaryData,
                        locationData: includeLocation ? recording.locationData : nil,
                        locationAddress: includeLocation ? locationAddress : nil
                    )
                }

                AppLog.shared.summarization("\(format.displayName) generated successfully, size: \(exportData.count) bytes")

                exportDataToShare = exportData
                exportFileName = sanitizeFileName("\(summaryData.recordingName)_Summary", fileExtension: format.fileExtension)
                exportSubject = "\(format.displayName) Summary - \(summaryData.recordingName)"
                exportIconSystemName = format.iconSystemName
                showingShareSheet = true

                AppLog.shared.summarization("Opening share sheet", level: .debug)
            } catch {
                AppLog.shared.summarization("\(format.displayName) export failed: \(error)", level: .error)
                exportError = "Failed to generate \(format.displayName): \(error.localizedDescription)"
            }

            isExporting = false
            activeExportFormat = nil
        }
    }

    private func sanitizeFileName(_ fileName: String, fileExtension: String) -> String {
        let invalidCharacters = CharacterSet(charactersIn: "\\/:*?\"<>|")
        let sanitized = fileName.components(separatedBy: invalidCharacters).joined(separator: "_")
        if sanitized.lowercased().hasSuffix(".\(fileExtension.lowercased())") {
            return sanitized
        }
        return sanitized + ".\(fileExtension)"
    }
}

// MARK: - Enhanced Task Row Component

struct EnhancedTaskRowView: View {
    let task: TaskItem
    let recordingName: String
    @StateObject private var integrationManager = SystemIntegrationManager()
    @State private var activeIntegrationSheet: SystemIntegrationSheet?
    @State private var pendingIntegrationDestination: SystemIntegrationDestination?
    @State private var calendarEditorResult: CalendarEventEditorResult?
    @State private var showingSuccessAlert = false
    @State private var showingErrorAlert = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Priority indicator
            Circle()
                .fill(priorityColor)
                .frame(width: 8, height: 8)
                .padding(.top, 6)

            // Task content
            VStack(alignment: .leading, spacing: 4) {
                // Task text - sanitized for display
                Text(task.text.sanitizedPlainText())
                    .font(.body)
                    .foregroundColor(.primary)
                    .lineLimit(nil)

                // Task metadata
                HStack {
                    Image(systemName: task.category.icon)
                        .font(.caption2)
                        .foregroundColor(categoryColor)

                    Text(task.category.rawValue)
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    if let timeRef = task.timeReference {
                        Image(systemName: "clock")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        Text(timeRef)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }

                    Spacer()
                }

                // Integration button
                HStack {
                    Spacer()

                    Button(action: {
                        activeIntegrationSheet = .selection
                    }) {
                        HStack(spacing: 4) {
                            Image(systemName: "plus.circle")
                                .font(.caption)
                            Text("Add to System")
                                .font(.caption)
                                .fontWeight(.medium)
                        }
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .disabled(integrationManager.isProcessing)
                    .accessibilityLabel("Add task to system")
                    .accessibilityHint("Choose Reminders, Calendar, or Google Calendar.")
                }
            }

            Spacer()
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(Color(.secondarySystemGroupedBackground).opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .sheet(item: $activeIntegrationSheet, onDismiss: handleIntegrationSheetDismissed) { sheet in
            switch sheet {
            case .selection:
                IntegrationSelectionView(
                    title: "Add Task to System",
                    subtitle: "Choose where you'd like to add this task",
                    onRemindersSelected: {
                        pendingIntegrationDestination = .reminders
                    },
                    onCalendarSelected: {
                        pendingIntegrationDestination = .calendar
                    },
                    onGoogleCalendarSelected: {
                        pendingIntegrationDestination = .googleCalendar
                    }
                )
                .nativeMacModalSizing(width: 560, height: 500)

            case .calendar(let draft):
                CalendarEventEditorView(draft: draft) { result in
                    calendarEditorResult = result
                    activeIntegrationSheet = nil
                }
            }
        }
        .alert("Success", isPresented: $showingSuccessAlert) {
            Button("OK") { }
        } message: {
            Text("Task successfully added to system.")
        }
        .alert("Error", isPresented: $showingErrorAlert) {
            Button("OK") { }
        } message: {
            Text(integrationManager.lastError ?? "Failed to add task to system.")
        }
        .background(Color(.secondarySystemGroupedBackground).opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Task")
        .accessibilityValue(
            "\(task.text.sanitizedPlainText()), \(task.priority.rawValue) priority, \(task.category.rawValue)"
        )
    }

    private func handleIntegrationSheetDismissed() {
        if let destination = pendingIntegrationDestination {
            pendingIntegrationDestination = nil

            Task { @MainActor in
                switch destination {
                case .reminders:
                    let success = await integrationManager.addTaskToReminders(task, recordingName: recordingName)
                    if success {
                        showingSuccessAlert = true
                    } else {
                        showingErrorAlert = true
                    }

                case .calendar:
                    guard let draft = await integrationManager.prepareTaskCalendarEvent(
                        task,
                        recordingName: recordingName
                    ) else {
                        showingErrorAlert = true
                        return
                    }
                    activeIntegrationSheet = .calendar(draft)

                case .googleCalendar:
                    integrationManager.addTaskToGoogleCalendar(task, recordingName: recordingName)
                }
            }
            return
        }

        guard let result = calendarEditorResult else { return }
        calendarEditorResult = nil

        switch result {
        case .saved:
            showingSuccessAlert = true
        case .failed(let message):
            integrationManager.lastError = message
            showingErrorAlert = true
        case .canceled, .deleted:
            break
        }
    }

    private var priorityColor: Color {
        switch task.priority {
        case .high: return .red
        case .medium: return .orange
        case .low: return .green
        }
    }

    private var categoryColor: Color {
        switch task.category {
        case .call: return .bisonActionForeground
        case .meeting: return .orange
        case .purchase: return .green
        case .research: return .indigo
        case .email: return .purple
        case .travel: return .cyan
        case .health: return .red
        case .general: return .gray
        }
    }
}

// MARK: - Enhanced Reminder Row Component

struct EnhancedReminderRowView: View {
    let reminder: ReminderItem
    let recordingName: String
    @StateObject private var integrationManager = SystemIntegrationManager()
    @State private var activeIntegrationSheet: SystemIntegrationSheet?
    @State private var pendingIntegrationDestination: SystemIntegrationDestination?
    @State private var calendarEditorResult: CalendarEventEditorResult?
    @State private var showingSuccessAlert = false
    @State private var showingErrorAlert = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Urgency indicator
            Image(systemName: reminder.urgency.icon)
                .foregroundColor(urgencyColor)
                .font(.caption)
                .padding(.top, 2)

            // Reminder content
            VStack(alignment: .leading, spacing: 4) {
                // Reminder text - sanitized for display
                Text(reminder.text.sanitizedPlainText())
                    .font(.body)
                    .foregroundColor(.primary)
                    .lineLimit(nil)

                // Reminder metadata
                HStack {
                    Text(reminder.urgency.rawValue)
                        .font(.caption2)
                        .foregroundColor(urgencyColor)
                        .fontWeight(.medium)

                    Image(systemName: "clock")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    Text(reminder.timeReference.displayText)
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    Spacer()
                }

                // Integration button
                HStack {
                    Spacer()

                    Button(action: {
                        activeIntegrationSheet = .selection
                    }) {
                        HStack(spacing: 4) {
                            Image(systemName: "plus.circle")
                                .font(.caption)
                            Text("Add to System")
                                .font(.caption)
                                .fontWeight(.medium)
                        }
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .disabled(integrationManager.isProcessing)
                    .accessibilityLabel("Add reminder to system")
                    .accessibilityHint("Choose Reminders, Calendar, or Google Calendar.")
                }
            }

            Spacer()
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(Color(.secondarySystemGroupedBackground).opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .sheet(item: $activeIntegrationSheet, onDismiss: handleIntegrationSheetDismissed) { sheet in
            switch sheet {
            case .selection:
                IntegrationSelectionView(
                    title: "Add Reminder to System",
                    subtitle: "Choose where you'd like to add this reminder",
                    onRemindersSelected: {
                        pendingIntegrationDestination = .reminders
                    },
                    onCalendarSelected: {
                        pendingIntegrationDestination = .calendar
                    },
                    onGoogleCalendarSelected: {
                        pendingIntegrationDestination = .googleCalendar
                    }
                )
                .nativeMacModalSizing(width: 560, height: 500)

            case .calendar(let draft):
                CalendarEventEditorView(draft: draft) { result in
                    calendarEditorResult = result
                    activeIntegrationSheet = nil
                }
            }
        }
        .alert("Success", isPresented: $showingSuccessAlert) {
            Button("OK") { }
        } message: {
            Text("Reminder successfully added to system.")
        }
        .alert("Error", isPresented: $showingErrorAlert) {
            Button("OK") { }
        } message: {
            Text(integrationManager.lastError ?? "Failed to add reminder to system.")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reminder")
        .accessibilityValue(
            "\(reminder.text.sanitizedPlainText()), \(reminder.urgency.rawValue), \(reminder.timeReference.displayText)"
        )
    }

    private func handleIntegrationSheetDismissed() {
        if let destination = pendingIntegrationDestination {
            pendingIntegrationDestination = nil

            Task { @MainActor in
                switch destination {
                case .reminders:
                    let success = await integrationManager.addReminderToReminders(
                        reminder,
                        recordingName: recordingName
                    )
                    if success {
                        showingSuccessAlert = true
                    } else {
                        showingErrorAlert = true
                    }

                case .calendar:
                    guard let draft = await integrationManager.prepareReminderCalendarEvent(
                        reminder,
                        recordingName: recordingName
                    ) else {
                        showingErrorAlert = true
                        return
                    }
                    activeIntegrationSheet = .calendar(draft)

                case .googleCalendar:
                    integrationManager.addReminderToGoogleCalendar(
                        reminder,
                        recordingName: recordingName
                    )
                }
            }
            return
        }

        guard let result = calendarEditorResult else { return }
        calendarEditorResult = nil

        switch result {
        case .saved:
            showingSuccessAlert = true
        case .failed(let message):
            integrationManager.lastError = message
            showingErrorAlert = true
        case .canceled, .deleted:
            break
        }
    }

    private var urgencyColor: Color {
        switch reminder.urgency {
        case .immediate: return .red
        case .today: return .orange
        case .thisWeek: return .yellow
        case .later: return .bisonActionForeground
        }
    }
}

// MARK: - Selectable Title Row View

struct SelectableTitleRowView: View {
    let title: TitleItem
    let isCurrentTitle: Bool
    let onSelect: (TitleItem) -> Void
    let onEdit: (TitleItem) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Selection indicator
            Button(action: {
                onSelect(title)
            }) {
                Image(systemName: isCurrentTitle ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(isCurrentTitle ? .green : .gray)
            }
            .disabled(isCurrentTitle)
            .accessibilityLabel(isCurrentTitle ? "Current title selected" : "Use this title")

            VStack(alignment: .leading, spacing: 4) {
                // Title text - sanitized for display (includes quote stripping)
                Text(title.text.sanitizedForTitle())
                    .font(.body)
                    .foregroundColor(isCurrentTitle ? .green : .primary)
                    .fontWeight(isCurrentTitle ? .medium : .regular)
                    .multilineTextAlignment(.leading)

                // Title metadata
                HStack {
                    // Category
                    Image(systemName: title.category.icon)
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    Text(title.category.rawValue)
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    Spacer()

                    if isCurrentTitle {
                        Text("Current")
                            .font(.caption2)
                            .fontWeight(.medium)
                            .foregroundColor(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.1))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
            }

            // Edit button
            Button(action: {
                onEdit(title)
            }) {
                Image(systemName: "pencil")
                    .font(.caption)
                    .foregroundColor(.accentColor)
            }
            .accessibilityLabel("Edit title \(title.text.sanitizedForTitle())")
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(isCurrentTitle ? Color.green.opacity(0.05) : Color(.secondarySystemGroupedBackground).opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title.text.sanitizedForTitle())
        .accessibilityValue(isCurrentTitle ? "Current title, \(title.category.rawValue)" : title.category.rawValue)
    }
}

// MARK: - Title Selector View

struct TitleSelectorView: View {
    let titles: [TitleItem]
    let currentTitle: String
    let onTitleSelected: (String) -> Void
    let onCustomTitle: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var customTitleText = ""
    @State private var showingCustomTitleField = false
    @State private var selectedTitle: String
    @State private var applyingCustomTitle = false

    init(
        titles: [TitleItem],
        currentTitle: String,
        onTitleSelected: @escaping (String) -> Void,
        onCustomTitle: @escaping (String) -> Void
    ) {
        self.titles = titles
        self.currentTitle = currentTitle
        self.onTitleSelected = onTitleSelected
        self.onCustomTitle = onCustomTitle
        self._selectedTitle = State(initialValue: currentTitle)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Header
                VStack(alignment: .leading, spacing: 8) {
                    Text("Choose Recording Title")
                        .font(.title2)
                        .fontWeight(.bold)

                    Text("Select from AI-generated titles or create your own")
                        .font(.body)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background(Color(.systemGroupedBackground))

                // Current title
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text("Current Title")
                            .font(.headline)
                        Spacer()
                    }

                    Text(selectedTitle)
                        .font(.body)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.green.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(.horizontal, 20)
                .padding(.bottom, 8)

                // Title options
                ScrollView {
                    LazyVStack(spacing: 12) {
                        // Generated titles section
                        if !titles.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Image(systemName: "brain.head.profile")
                                        .foregroundColor(.bisonActionForeground)
                                    Text("AI-Generated Titles")
                                        .font(.headline)
                                    Spacer()
                                }

                                ForEach(titles.sorted { $0.confidence > $1.confidence }, id: \.id) { title in
                                    TitleOptionRow(
                                        title: title,
                                        isSelected: title.text == selectedTitle,
                                        onSelect: {
                                            selectTitle(title.text)
                                        }
                                    )
                                }
                            }
                            .padding(16)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }

                        // Custom title section
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Image(systemName: "pencil")
                                    .foregroundColor(.orange)
                                Text("Custom Title")
                                    .font(.headline)
                                Spacer()
                            }

                            if showingCustomTitleField {
                                VStack(spacing: 12) {
                                    TextField("Enter custom title...", text: $customTitleText)
                                        .textFieldStyle(.roundedBorder)

                                    HStack {
                                        Button("Cancel") {
                                            showingCustomTitleField = false
                                            customTitleText = ""
                                        }
                                        .buttonStyle(.bordered)

                                        Spacer()

                                        Button("Use This Title") {
                                            let trimmedTitle = customTitleText.trimmingCharacters(in: .whitespacesAndNewlines)
                                            #if os(macOS)
                                            selectedTitle = trimmedTitle
                                            applyingCustomTitle = true
                                            showingCustomTitleField = false
                                            #else
                                            onCustomTitle(trimmedTitle)
                                            dismiss()
                                            #endif
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.bisonPrimaryAction)
                                        .disabled(customTitleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                    }
                                }
                            } else {
                                Button(action: {
                                    showingCustomTitleField = true
                                    customTitleText = ""
                                }) {
                                    HStack {
                                        Image(systemName: "plus.circle")
                                        Text("Create Custom Title")
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                #if os(macOS)
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        applyTitle()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                #else
                ToolbarItem(placement: .topBarTrailing) {
                    SheetDoneButton {
                        dismiss()
                    }
                }
                #endif
            }
        }
    }

    private func selectTitle(_ title: String) {
        #if os(macOS)
        selectedTitle = title
        applyingCustomTitle = false
        #else
        onTitleSelected(title)
        dismiss()
        #endif
    }

    private func applyTitle() {
        let trimmedTitle = selectedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return }

        if applyingCustomTitle {
            onCustomTitle(trimmedTitle)
        } else {
            onTitleSelected(trimmedTitle)
        }
        dismiss()
    }
}

// MARK: - Title Option Row

struct TitleOptionRow: View {
    let title: TitleItem
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                // Selection indicator
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(isSelected ? .green : .gray)

                VStack(alignment: .leading, spacing: 4) {
                    // Title text - sanitized for display (includes quote stripping)
                    Text(title.text.sanitizedForTitle())
                        .font(.body)
                        .foregroundColor(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    // Metadata
                    HStack {
                        Image(systemName: title.category.icon)
                            .font(.caption2)
                        Text(title.category.rawValue)
                            .font(.caption2)

                        Spacer()
                    }
                    .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background(isSelected ? Color.green.opacity(0.1) : Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title.text.sanitizedForTitle())
        .accessibilityValue(isSelected ? "Selected, \(title.category.rawValue)" : title.category.rawValue)
    }
}

// MARK: - Date/Time Editor View

struct DateTimeEditorView: View {
    let currentDate: Date
    let onDateTimeSelected: (Date) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedDate: Date
    @State private var selectedTime: Date

    init(currentDate: Date, onDateTimeSelected: @escaping (Date) -> Void) {
        self.currentDate = currentDate
        self.onDateTimeSelected = onDateTimeSelected
        self._selectedDate = State(initialValue: currentDate)
        self._selectedTime = State(initialValue: currentDate)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Header
                VStack(alignment: .leading, spacing: 8) {
                    Text("Set Recording Date & Time")
                        .font(.title2)
                        .fontWeight(.bold)

                    Text("Choose the date and time when this recording was made")
                        .font(.body)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background(Color(.systemGroupedBackground))

                // Current date display
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundColor(.bisonActionForeground)
                        Text("Current Date & Time")
                            .font(.headline)
                        Spacer()
                    }

                    Text(formatFullDateTime(currentDate))
                        .font(.body)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(.horizontal, 20)
                .padding(.bottom, 8)

                // Date and time pickers
                ScrollView {
                    VStack(spacing: 24) {
                        // Date picker section
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Image(systemName: "calendar")
                                    .foregroundColor(.orange)
                                Text("Select Date")
                                    .font(.headline)
                                Spacer()
                            }

                            DatePicker(
                                "Date",
                                selection: $selectedDate,
                                displayedComponents: .date
                            )
                            .datePickerStyle(.graphical)
                            .labelsHidden()
                        }
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                        // Time picker section
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Image(systemName: "clock")
                                    .foregroundColor(.green)
                                Text("Select Time")
                                    .font(.headline)
                                Spacer()
                            }

                            DatePicker(
                                "Time",
                                selection: $selectedTime,
                                displayedComponents: .hourAndMinute
                            )
                            .datePickerStyle(.wheel)
                            .labelsHidden()
                            .frame(height: 120)
                        }
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                        // Preview section
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Image(systemName: "eye")
                                    .foregroundColor(.purple)
                                Text("Preview")
                                    .font(.headline)
                                Spacer()
                            }

                            Text(formatFullDateTime(combinedDateTime))
                                .font(.body)
                                .fontWeight(.medium)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color.purple.opacity(0.1))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                        #if !os(macOS)
                        // Mobile sheets keep their existing in-content action flow.
                        VStack(spacing: 12) {
                            Button(action: applyDateTime) {
                                HStack {
                                    Image(systemName: "checkmark.circle")
                                    Text("Set This Date & Time")
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .font(.body)
                                .fontWeight(.medium)
                                .foregroundColor(.white)
                                .background(Color.bisonPrimaryAction)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }

                            Button(action: resetToOriginalAndApply) {
                                HStack {
                                    Image(systemName: "arrow.counterclockwise")
                                    Text("Reset to Original")
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .font(.body)
                                .fontWeight(.medium)
                                .foregroundColor(.orange)
                                .background(Color.orange.opacity(0.1))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                        }
                        #endif
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                #if os(macOS)
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .secondaryAction) {
                    Button("Reset to Original") {
                        resetToOriginal()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        applyDateTime()
                    }
                    .keyboardShortcut(.defaultAction)
                }
                #else
                ToolbarItem(placement: .topBarLeading) {
                    SheetCancelButton {
                        dismiss()
                    }
                }
                #endif
            }
        }
        .presentationDetents([.large])
    }

    private var combinedDateTime: Date {
        let calendar = Calendar.current
        let dateComponents = calendar.dateComponents([.year, .month, .day], from: selectedDate)
        let timeComponents = calendar.dateComponents([.hour, .minute], from: selectedTime)

        var combined = DateComponents()
        combined.year = dateComponents.year
        combined.month = dateComponents.month
        combined.day = dateComponents.day
        combined.hour = timeComponents.hour
        combined.minute = timeComponents.minute

        return calendar.date(from: combined) ?? selectedDate
    }

    private func resetToOriginal() {
        selectedDate = currentDate
        selectedTime = currentDate
    }

    private func applyDateTime() {
        onDateTimeSelected(combinedDateTime)
        dismiss()
    }

    private func resetToOriginalAndApply() {
        onDateTimeSelected(currentDate)
        dismiss()
    }

    private func formatFullDateTime(_ date: Date) -> String {
        return UserPreferences.shared.formatFullDateTime(date)
    }
}

// MARK: - Location Picker View

struct LocationPickerView: View {
    let onLocationSelected: (LocationData) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var locationManager = LocationManager()
    @State private var searchText = ""
    @State private var searchResults: [LocationSearchResult] = []
    @State private var isSearching = false
    @State private var searchError: String?
    @State private var showingManualEntry = false
    @State private var manualLatitude = ""
    @State private var manualLongitude = ""
    @State private var isGettingCurrentLocation = false
    @State private var searchTask: Task<Void, Never>?
    @State private var selectedLocation: LocationData?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Header
                VStack(alignment: .leading, spacing: 8) {
                    Text("Add Recording Location")
                        .font(.title2)
                        .fontWeight(.bold)

                    Text("Search for a location, use your current location, or enter coordinates manually")
                        .font(.body)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background(Color(.systemGroupedBackground))

                #if os(macOS)
                if selectedLocation != nil {
                    Label("Location selected. Choose Apply to save it.", systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                }
                #endif

                ScrollView {
                    VStack(spacing: 24) {
                        // Current location option
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Image(systemName: "location")
                                    .foregroundColor(.bisonActionForeground)
                                Text("Use Current Location")
                                    .font(.headline)
                                Spacer()
                            }

                            Button(action: {
                                requestCurrentLocation()
                            }) {
                                HStack {
                                    if isGettingCurrentLocation {
                                        ProgressView()
                                            .scaleEffect(0.8)
                                            .tint(.white)
                                    } else {
                                        Image(systemName: "location.circle")
                                    }
                                    Text(isGettingCurrentLocation ? "Getting Location..." : "Get Current Location")
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .font(.body)
                                .fontWeight(.medium)
                                .foregroundColor(.white)
                                .background(isGettingCurrentLocation ? Color.gray : Color.bisonPrimaryAction)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .disabled(isGettingCurrentLocation)
                        }
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                        // Search location option
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Image(systemName: "magnifyingglass")
                                    .foregroundColor(.green)
                                Text("Search Location")
                                    .font(.headline)
                                Spacer()
                            }

                            HStack {
                                TextField("Search for a place...", text: $searchText)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit {
                                        searchForLocation()
                                    }

                                Button(action: searchForLocation) {
                                    Image(systemName: "magnifyingglass")
                                        .foregroundColor(.accentColor)
                                }
                            }

                            if isSearching {
                                HStack {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                    Text("Searching...")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }

                            // Search error message
                            if let searchError = searchError {
                                HStack {
                                    Image(systemName: "exclamationmark.triangle")
                                        .foregroundColor(.orange)
                                        .font(.caption)

                                    Text(searchError)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .multilineTextAlignment(.leading)
                                }
                                .padding(.vertical, 4)
                            }

                            // Search results (top matches)
                            if !searchResults.isEmpty {
                                VStack(spacing: 8) {
                                    ForEach(searchResults, id: \.id) { result in
                                        LocationResultRow(
                                            result: result,
                                            onSelect: { selectedResult in
                                                let locationData = LocationData(
                                                    latitude: selectedResult.latitude,
                                                    longitude: selectedResult.longitude,
                                                    timestamp: Date(),
                                                    accuracy: 5.0, // Approximate accuracy for search results
                                                    address: selectedResult.address
                                                )
                                                selectLocation(locationData)
                                            }
                                        )
                                    }
                                }
                            }
                        }
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                        // Manual entry option
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Image(systemName: "pencil")
                                    .foregroundColor(.orange)
                                Text("Manual Entry")
                                    .font(.headline)
                                Spacer()
                            }

                            if showingManualEntry {
                                VStack(spacing: 12) {
                                    HStack {
                                        VStack(alignment: .leading) {
                                            Text("Latitude")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                            TextField("e.g. 37.7749", text: $manualLatitude)
                                                .textFieldStyle(.roundedBorder)
                                                .keyboardType(.decimalPad)
                                        }

                                        VStack(alignment: .leading) {
                                            Text("Longitude")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                            TextField("e.g. -122.4194", text: $manualLongitude)
                                                .textFieldStyle(.roundedBorder)
                                                .keyboardType(.decimalPad)
                                        }
                                    }

                                    HStack {
                                        Button("Cancel") {
                                            showingManualEntry = false
                                            manualLatitude = ""
                                            manualLongitude = ""
                                        }
                                        .buttonStyle(.bordered)

                                        Spacer()

                                        Button("Use This Location") {
                                            useManualLocation()
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.bisonPrimaryAction)
                                        .disabled(!isValidManualEntry)
                                    }
                                }
                            } else {
                                Button(action: {
                                    showingManualEntry = true
                                }) {
                                    HStack {
                                        Image(systemName: "plus.circle")
                                        Text("Enter Coordinates")
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(16)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                #if os(macOS)
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        applySelectedLocation()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedLocation == nil)
                }
                #else
                ToolbarItem(placement: .topBarLeading) {
                    SheetCancelButton {
                        dismiss()
                    }
                }
                #endif
            }
        }
        .presentationDetents([.large])
        .onDisappear {
            searchTask?.cancel()
            searchTask = nil
        }
    }

    private var isValidManualEntry: Bool {
        guard let lat = Double(manualLatitude),
              let lng = Double(manualLongitude) else {
            return false
        }
        // Check for NaN, infinity, and valid coordinate ranges
        guard lat.isFinite && lng.isFinite &&
              !lat.isNaN && !lng.isNaN &&
              lat >= -90 && lat <= 90 && lng >= -180 && lng <= 180 else {
            return false
        }
        return true
    }

    private func requestCurrentLocation() {
        AppLog.shared.summarization("Requesting current location...", level: .debug)
        isGettingCurrentLocation = true

        locationManager.requestCurrentLocation { location in
            DispatchQueue.main.async {
                guard let location = location else {
                    AppLog.shared.summarization("Failed to get current location", level: .error)
                    self.isGettingCurrentLocation = false
                    return
                }

                AppLog.shared.summarization("Got current location", level: .debug)

                // Reverse geocode to get address
                self.locationManager.reverseGeocodeLocation(location) { address in
                    let finalLocationData = LocationData(
                        latitude: location.coordinate.latitude,
                        longitude: location.coordinate.longitude,
                        timestamp: location.timestamp,
                        accuracy: location.horizontalAccuracy,
                        address: address ?? "Current Location"
                    )

                    DispatchQueue.main.async {
                        self.isGettingCurrentLocation = false
                        self.selectLocation(finalLocationData)
                    }
                }
            }
        }
    }

    private func searchForLocation() {
        let trimmedText = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedText.count >= 2 else {
            searchError = "Please enter at least two characters"
            return
        }

        searchTask?.cancel()
        searchResults = []
        searchError = nil
        isSearching = true

        let query = trimmedText
        searchTask = Task {
            await performLocationSearch(for: query)
        }
    }

    private func performLocationSearch(for query: String) async {
        await MainActor.run {
            self.isSearching = true
            self.searchResults = []
            self.searchError = nil
        }

        defer {
            Task { @MainActor in
                self.isSearching = false
            }
        }

        do {
            var results = try await runLocalSearch(query: query)
            if results.isEmpty {
                results = await runGeocodeFallback(query: query)
            }

            if Task.isCancelled { return }

            await MainActor.run {
                if results.isEmpty {
                    self.searchError = "No locations found for '\(query)'. Try refining your search."
                } else {
                    self.searchResults = Array(results.prefix(10))
                }
            }
        } catch is CancellationError {
            // Ignore cancellation
        } catch {
            if Task.isCancelled { return }
            await MainActor.run {
                self.searchError = "Location search failed. Please try again."
            }
        }

        await MainActor.run {
            self.searchTask = nil
        }
    }

    private func runLocalSearch(query: String) async throws -> [LocationSearchResult] {
        let currentLocation = await MainActor.run { locationManager.currentLocation }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.address, .pointOfInterest]

        if let currentLocation = currentLocation {
            request.region = MKCoordinateRegion(
                center: currentLocation.coordinate,
                span: MKCoordinateSpan(latitudeDelta: 1.5, longitudeDelta: 1.5)
            )
        }

        let search = MKLocalSearch(request: request)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                search.start { response, error in
                    if let error = error {
                        continuation.resume(throwing: error)
                        return
                    }

                    let items = response?.mapItems ?? []
                    let results = items.compactMap { self.makeSearchResult(from: $0, fallbackName: query) }
                    continuation.resume(returning: self.deduplicate(results))
                }
            }
        } onCancel: { [search] in
            search.cancel()
        }
    }

    private func runGeocodeFallback(query: String) async -> [LocationSearchResult] {
        let geocoder = CLGeocoder()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                geocoder.geocodeAddressString(query) { placemarks, error in
                    if error != nil {
                        continuation.resume(returning: [])
                        return
                    }

                    let results = (placemarks ?? []).compactMap { placemark -> LocationSearchResult? in
                        guard let coordinate = placemark.location?.coordinate else { return nil }

                        let name = placemark.name ?? query
                        let address = self.buildAddressComponents(from: MKPlacemark(placemark: placemark))

                        return LocationSearchResult(
                            id: UUID(),
                            name: name,
                            address: address,
                            latitude: coordinate.latitude,
                            longitude: coordinate.longitude
                        )
                    }

                    continuation.resume(returning: self.deduplicate(results))
                }
            }
        } onCancel: { [geocoder] in
            geocoder.cancelGeocode()
        }
    }

    private nonisolated func makeSearchResult(from mapItem: MKMapItem, fallbackName: String) -> LocationSearchResult? {
        let coordinate = mapItem.placemark.coordinate
        guard CLLocationCoordinate2DIsValid(coordinate) else { return nil }

        let name = mapItem.name ?? mapItem.placemark.name ?? fallbackName
        let address = buildAddressComponents(from: mapItem.placemark)

        return LocationSearchResult(
            id: UUID(),
            name: name,
            address: address,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude
        )
    }

    private nonisolated func buildAddressComponents(from placemark: MKPlacemark) -> String {
        if let postalAddress = placemark.postalAddress {
            let formatter = CNPostalAddressFormatter()
            let formatted = formatter.string(from: postalAddress).replacingOccurrences(of: "\n", with: ", ")
            return formatted
        }

        var components: [String] = []

        if let subThoroughfare = placemark.subThoroughfare, !subThoroughfare.isEmpty {
            components.append(subThoroughfare)
        }
        if let thoroughfare = placemark.thoroughfare, !thoroughfare.isEmpty {
            components.append(thoroughfare)
        }
        if let locality = placemark.locality, !locality.isEmpty {
            components.append(locality)
        }
        if let administrativeArea = placemark.administrativeArea, !administrativeArea.isEmpty {
            components.append(administrativeArea)
        }
        if let postalCode = placemark.postalCode, !postalCode.isEmpty {
            components.append(postalCode)
        }
        if let country = placemark.country, !country.isEmpty {
            components.append(country)
        }

        if components.isEmpty, let title = placemark.title {
            return title
        }

        return components.joined(separator: ", ")
    }

    private nonisolated func deduplicate(_ results: [LocationSearchResult]) -> [LocationSearchResult] {
        var seen: Set<String> = []
        var unique: [LocationSearchResult] = []

        for result in results {
            let key = String(format: "%.6f|%.6f", result.latitude, result.longitude)
            if seen.insert(key).inserted {
                unique.append(result)
            }
        }

        return unique
    }

    private func useManualLocation() {
        guard let lat = Double(manualLatitude),
              let lng = Double(manualLongitude) else {
            AppLog.shared.summarization("Failed to parse manual coordinates", level: .error)
            return
        }

        // Additional safety check for NaN/infinite values
        guard lat.isFinite && lng.isFinite &&
              !lat.isNaN && !lng.isNaN &&
              lat >= -90 && lat <= 90 && lng >= -180 && lng <= 180 else {
            AppLog.shared.summarization("Invalid coordinate values", level: .error)
            return
        }

        let locationData = LocationData(
            latitude: lat,
            longitude: lng,
            timestamp: Date(),
            accuracy: 0.0, // Manual entry has no accuracy
            address: "Manual: \(lat), \(lng)"
        )

        AppLog.shared.summarization("Using manual location", level: .debug)
        selectLocation(locationData)
    }

    private func selectLocation(_ location: LocationData) {
        #if os(macOS)
        selectedLocation = location
        #else
        onLocationSelected(location)
        dismiss()
        #endif
    }

    private func applySelectedLocation() {
        guard let selectedLocation else { return }
        onLocationSelected(selectedLocation)
        dismiss()
    }
}

// MARK: - Location Search Result

struct LocationSearchResult {
    let id: UUID
    let name: String
    let address: String
    let latitude: Double
    let longitude: Double
}

// MARK: - Location Result Row

struct LocationResultRow: View {
    let result: LocationSearchResult
    let onSelect: (LocationSearchResult) -> Void

    var body: some View {
        Button(action: {
            onSelect(result)
        }) {
            HStack(spacing: 12) {
                Image(systemName: "mappin.circle")
                    .font(.title2)
                    .foregroundColor(.bisonActionForeground)

                VStack(alignment: .leading, spacing: 2) {
                    Text(result.name)
                        .font(.body)
                        .fontWeight(.medium)
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text(result.address)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text("Lat: \(result.latitude, specifier: "%.4f"), Lng: \(result.longitude, specifier: "%.4f")")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Static Location Map View

#if os(iOS)
@MainActor
private final class MapSnapshotCache {
    static let shared = MapSnapshotCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 12
    }

    func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: UIImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString)
    }
}

// MapSnapshotStorage is now in a shared file

private enum MapSnapshotError: Error {
    case invalidSize
    case noSnapshot
}

private enum MapSnapshotGenerator {
    static func generateSnapshot(
        coordinate: CLLocationCoordinate2D,
        size: CGSize,
        span: MKCoordinateSpan = MKCoordinateSpan(latitudeDelta: 0.005, longitudeDelta: 0.005),
        scale: CGFloat
    ) async throws -> UIImage {
        guard size.width.isFinite,
              size.height.isFinite,
              size.width > 4,
              size.height > 4 else {
            throw MapSnapshotError.invalidSize
        }

        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(center: coordinate, span: span)
        options.size = size
        options.scale = scale
        options.pointOfInterestFilter = .excludingAll
        options.showsBuildings = true

        let snapshotter = MKMapSnapshotter(options: options)

        let snapshot: MKMapSnapshotter.Snapshot = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MKMapSnapshotter.Snapshot, Error>) in
            snapshotter.start { snapshot, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }

                guard let snapshot else {
                    continuation.resume(throwing: MapSnapshotError.noSnapshot)
                    return
                }

                continuation.resume(returning: snapshot)
            }
        }

        return render(snapshot: snapshot, coordinate: coordinate, scale: scale)
    }

    static func fallbackSnapshot(
        for locationData: LocationData,
        size: CGSize,
        scale: CGFloat
    ) -> UIImage {
        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = scale

        let renderer = UIGraphicsImageRenderer(size: size, format: rendererFormat)
        let coordinateText = String(
            format: "Lat: %.4f\nLon: %.4f",
            locationData.latitude,
            locationData.longitude
        )

        return renderer.image { context in
            let bounds = CGRect(origin: .zero, size: size)
            UIColor.systemGray5.setFill()
            context.fill(bounds)

            if let pin = pinImage {
                let pinSize = CGSize(width: 36, height: 36)
                let pinOrigin = CGPoint(
                    x: bounds.midX - pinSize.width / 2,
                    y: bounds.midY - pinSize.height - 28
                )
                pin.draw(in: CGRect(origin: pinOrigin, size: pinSize))
            }

            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineSpacing = 4

            let titleAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 16, weight: .semibold),
                .foregroundColor: UIColor.label,
                .paragraphStyle: paragraph
            ]

            let subtitleAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: UIColor.secondaryLabel,
                .paragraphStyle: paragraph
            ]

            let titleRect = CGRect(
                x: 0,
                y: bounds.midY - 16,
                width: bounds.width,
                height: 20
            )
            "Recording Location".draw(in: titleRect, withAttributes: titleAttributes)

            let subtitleRect = CGRect(
                x: 0,
                y: titleRect.maxY + 2,
                width: bounds.width,
                height: 32
            )
            coordinateText.draw(in: subtitleRect, withAttributes: subtitleAttributes)
        }
    }

    private static func render(
        snapshot: MKMapSnapshotter.Snapshot,
        coordinate: CLLocationCoordinate2D,
        scale: CGFloat
    ) -> UIImage {
        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = scale

        let renderer = UIGraphicsImageRenderer(size: snapshot.image.size, format: rendererFormat)
        let pin = pinImage

        return renderer.image { _ in
            snapshot.image.draw(at: .zero)

            if let pin {
                let point = snapshot.point(for: coordinate)
                let pinSize = pin.size
                let origin = CGPoint(
                    x: point.x - pinSize.width / 2,
                    y: point.y - pinSize.height
                )
                pin.draw(in: CGRect(origin: origin, size: pinSize))
            }
        }
    }

    private static var pinImage: UIImage? {
        let configuration = UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
        return UIImage(systemName: "mappin.circle.fill", withConfiguration: configuration)?
            .withTintColor(.systemRed, renderingMode: .alwaysOriginal)
    }
}

private struct StaticLocationMapView: View {
    let summaryId: UUID
    let locationData: LocationData
    let size: CGSize

    @State private var snapshotImage: UIImage?
    @State private var isLoadingSnapshot = false
    @Environment(\.displayScale) private var displayScale

    private var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: locationData.latitude,
            longitude: locationData.longitude
        )
    }

    private var locationSignature: String {
        let safeLatitude = coordinate.latitude.isFinite ? coordinate.latitude : 0
        let safeLongitude = coordinate.longitude.isFinite ? coordinate.longitude : 0
        return String(format: "%.5f_%.5f", safeLatitude, safeLongitude)
    }

    private var snapshotKey: String? {
        guard size.width.isFinite,
              size.height.isFinite,
              size.width > 4,
              size.height > 4,
              coordinate.latitude.isFinite,
              coordinate.longitude.isFinite else {
            return nil
        }

        let widthComponent = Int(size.width.rounded(.toNearestOrEven))
        let heightComponent = Int(size.height.rounded(.toNearestOrEven))

        return String(
            format: "%@_%.4f_%.4f_%d_%d",
            summaryId.uuidString,
            coordinate.latitude,
            coordinate.longitude,
            widthComponent,
            heightComponent
        )
    }

    var body: some View {
        ZStack {
            if let snapshotImage {
                Image(uiImage: snapshotImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Color(.systemGray5)
                    .overlay {
                        if isLoadingSnapshot {
                            ProgressView()
                                .progressViewStyle(.circular)
                        } else {
                            Image(systemName: "map")
                                .font(.system(size: 34, weight: .medium))
                                .foregroundColor(.secondary)
                        }
                    }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .task(id: snapshotKey) {
            guard let snapshotKey else { return }
            await loadSnapshot(for: snapshotKey)
        }
    }

    private func loadSnapshot(for key: String) async {
        if let cachedImage = MapSnapshotCache.shared.image(forKey: key) {
            await MainActor.run {
                snapshotImage = cachedImage
                isLoadingSnapshot = false
            }
            return
        }

        let scale = await MainActor.run { displayScale }
        let signature = locationSignature

        if let storedImage = await loadStoredSnapshot(scale: scale, signature: signature) {
            MapSnapshotCache.shared.store(storedImage, forKey: key)

            await MainActor.run {
                snapshotImage = storedImage
                isLoadingSnapshot = false
            }
            return
        }

        guard await beginLoading() else { return }

        do {
            let image = try await MapSnapshotGenerator.generateSnapshot(
                coordinate: coordinate,
                size: size,
                scale: scale
            )

            if Task.isCancelled {
                await MainActor.run {
                    isLoadingSnapshot = false
                }
                return
            }

            MapSnapshotCache.shared.store(image, forKey: key)

            if let imageData = image.pngData() {
                Task.detached(priority: .utility) { [summaryId, signature, imageData] in
                    _ = MapSnapshotStorage.saveImageData(
                        imageData,
                        summaryId: summaryId,
                        locationSignature: signature
                    )
                }
            }

            await MainActor.run {
                snapshotImage = image
                isLoadingSnapshot = false
            }
        } catch {
            if Task.isCancelled {
                await MainActor.run {
                    isLoadingSnapshot = false
                }
                return
            }

            let fallback = MapSnapshotGenerator.fallbackSnapshot(
                for: locationData,
                size: size,
                scale: scale
            )
            MapSnapshotCache.shared.store(fallback, forKey: key)

            if let fallbackData = fallback.pngData() {
                Task.detached(priority: .utility) { [summaryId, signature, fallbackData] in
                    _ = MapSnapshotStorage.saveImageData(
                        fallbackData,
                        summaryId: summaryId,
                        locationSignature: signature
                    )
                }
            }

            await MainActor.run {
                snapshotImage = fallback
                isLoadingSnapshot = false
            }
        }
    }

    private func loadStoredSnapshot(scale: CGFloat, signature: String) async -> UIImage? {
        let data = await Task.detached(priority: .utility) { [summaryId, signature] in
            MapSnapshotStorage.loadData(
                summaryId: summaryId,
                locationSignature: signature
            )
        }.value

        guard let data else {
            return nil
        }

        return UIImage(data: data, scale: scale)
    }

    private func beginLoading() async -> Bool {
        return await MainActor.run {
            if snapshotImage != nil || isLoadingSnapshot {
                return false
            }
            isLoadingSnapshot = true
            return true
        }
    }
}
#else
/// Native macOS variant: a live (non-interactive) SwiftUI Map replaces the
/// UIGraphicsImageRenderer-based static snapshot pipeline.
private struct StaticLocationMapView: View {
    let summaryId: UUID
    let locationData: LocationData
    let size: CGSize

    private var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: locationData.latitude,
            longitude: locationData.longitude
        )
    }

    var body: some View {
        Map(initialPosition: .region(MKCoordinateRegion(
            center: coordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.005, longitudeDelta: 0.005)
        ))) {
            Marker("", coordinate: coordinate)
        }
        .allowsHitTesting(false)
        .frame(width: size.width, height: size.height)
        .clipped()
    }
}
#endif

// MARK: - Attachment Preview

#if os(iOS)
private struct SummaryAttachmentPDFView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.document = PDFDocument(url: url)
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        if uiView.document?.documentURL != url {
            uiView.document = PDFDocument(url: url)
        }
    }
}
#else
private struct SummaryAttachmentPDFView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.document = PDFDocument(url: url)
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        if nsView.document?.documentURL != url {
            nsView.document = PDFDocument(url: url)
        }
    }
}
#endif

// MARK: - Share Sheet

#if os(iOS)
struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]
    let subject: String?

    init(activityItems: [Any], subject: String? = nil) {
        self.activityItems = activityItems
        self.subject = subject
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)

        controller.excludedActivityTypes = [
            .addToReadingList,
            .assignToContact
        ]

        if let subject {
            controller.setValue(subject, forKey: "subject")
        }

        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {
        // No updates needed
    }
}

// MARK: - Export Activity Item

private final class ExportActivityItem: NSObject, UIActivityItemSource {
    private let data: Data
    private let fileName: String
    private let iconSystemName: String
    private var temporaryURL: URL?

    init(data: Data, fileName: String, iconSystemName: String) {
        self.data = data
        self.fileName = fileName
        self.iconSystemName = iconSystemName
        super.init()
    }

    deinit {
        if let temporaryURL,
           FileManager.default.fileExists(atPath: temporaryURL.path) {
            try? FileManager.default.removeItem(at: temporaryURL)
        }
    }

    // MARK: UIActivityItemSource

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any {
        ensureTemporaryURL() ?? data
    }

    func activityViewController(_ controller: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        if let url = ensureTemporaryURL() {
            return url
        }
        return data
    }

    func activityViewController(_ controller: UIActivityViewController, subjectForActivityType activityType: UIActivity.ActivityType?) -> String {
        fileName
    }

    func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = fileName
        if let iconImage = UIImage(systemName: iconSystemName) {
            metadata.iconProvider = NSItemProvider(object: iconImage)
        }
        return metadata
    }

    // MARK: - Helpers

    private func ensureTemporaryURL() -> URL? {
        if let temporaryURL,
           FileManager.default.fileExists(atPath: temporaryURL.path) {
            return temporaryURL
        }

        let tempDirectory = FileManager.default.temporaryDirectory
        let destination = tempDirectory.appendingPathComponent(fileName)

        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try data.write(to: destination, options: .atomic)
            temporaryURL = destination
            return destination
        } catch {
            AppLog.shared.summarization("Failed to write temporary export for sharing: \(error)", level: .error)
            return nil
        }
    }
}
#else
/// macOS twin of the iOS UIActivityItemSource: writes the export payload to a
/// temporary file that can be passed to NSSharingServicePicker.
final class ExportActivityItem {
    let fileURL: URL?

    init(data: Data, fileName: String, iconSystemName: String) {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try data.write(to: destination, options: .atomic)
            self.fileURL = destination
        } catch {
            AppLog.shared.summarization("Failed to write temporary export for sharing: \(error)", level: .error)
            self.fileURL = nil
        }
    }
}

struct ShareSheet: View {
    let activityItems: [Any]
    let subject: String?

    @Environment(\.dismiss) private var dismiss
    @State private var didRequestSharing = false
    @State private var shareUnavailable = false

    init(activityItems: [Any], subject: String? = nil) {
        self.activityItems = activityItems
        self.subject = subject
    }

    private var fileURLs: [URL] {
        activityItems.compactMap { item -> URL? in
            if let url = item as? URL, url.isFileURL { return url }
            if let export = item as? ExportActivityItem { return export.fileURL }
            return nil
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Share Export")
                .font(.headline)
            if fileURLs.isEmpty {
                Text("The exported file could not be prepared for sharing.")
                    .foregroundColor(.secondary)
            } else if shareUnavailable {
                Text("The sharing picker could not open. You can show the file in Finder instead.")
                    .foregroundColor(.secondary)
            } else {
                Text("Choose a Mac sharing service for the exported file.")
                    .foregroundColor(.secondary)
            }
            HStack {
                Button("Close") { dismiss() }
                if !fileURLs.isEmpty {
                    Button("Share…") {
                        presentSharingPicker()
                    }
                    .keyboardShortcut(.defaultAction)
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting(fileURLs)
                        dismiss()
                    }
                }
            }
        }
        .padding(24)
        .frame(minWidth: 380)
        .onAppear {
            guard !didRequestSharing, !fileURLs.isEmpty else { return }
            didRequestSharing = true
            DispatchQueue.main.async {
                presentSharingPicker()
            }
        }
    }

    @MainActor
    private func presentSharingPicker() {
        let presented = PlatformSharingPresenter.shared.present(
            items: fileURLs,
            subject: subject,
            onDismiss: { dismiss() }
        )
        shareUnavailable = !presented
    }
}
#endif

// MARK: - Note Editor Sheet

private struct NoteEditorSheet: View {
    @Binding var text: String
    var onSave: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $draft)
                    .focused($isFocused)
                    .padding()
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(20)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton {
                        dismiss()
                    }
                    #if os(macOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
                }
                ToolbarItem(placement: .confirmationAction) {
                    SheetConfirmButton(title: "Save") {
                        if onSave(draft) {
                            text = draft
                            dismiss()
                        }
                    }
                }
            }
        }
        .onAppear {
            draft = text
            isFocused = true
        }
    }
}

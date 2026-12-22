//
//  MLXSwiftSettingsView.swift
//  BisonNotes AI
//
//  Settings for the MLX Swift summarization engine.
//

import SwiftUI

// MARK: - Available MLX Models

struct MLXModelOption: Identifiable {
    let id: String          // HuggingFace model ID
    let displayName: String
    let description: String
    let downloadSize: String
    let downloadSizeBytes: Int64
    let parameters: String
    /// Minimum device RAM in GB required to run this model
    let requiredRAM: Double

    static let current: [MLXModelOption] = {
        var models = [
            MLXModelOption(
                id: MLXSwiftSettingsKeys.smallModelId,
                displayName: "Bonsai 2 2B",
                description: "Compact model for devices with limited memory.",
                downloadSize: "~1.21 GB",
                downloadSizeBytes: 1_213_000_000,
                parameters: "2B",
                requiredRAM: 4.0
            ),
            MLXModelOption(
                id: MLXSwiftSettingsKeys.defaultModelId,
                displayName: "Bonsai 2 4B",
                description: "Fast, memory-efficient model for on-device summaries.",
                downloadSize: "~1.88 GB",
                downloadSizeBytes: 1_884_000_000,
                parameters: "4B",
                requiredRAM: 6.0
            ),
            MLXModelOption(
                id: MLXSwiftSettingsKeys.largeModelId,
                displayName: "Bonsai 2 9B",
                description: "Slower but higher quality summaries.",
                downloadSize: "~3.48 GB",
                downloadSizeBytes: 3_475_000_000,
                parameters: "9B",
                requiredRAM: 8.0
            )
        ]

        #if os(macOS)
        models.append(MLXModelOption(
            id: MLXSwiftSettingsKeys.macModelId,
            displayName: "Bonsai 2.5 27B",
            description: "Laptop-class reasoning for high-memory Apple silicon Macs.",
            downloadSize: "~8.62 GB",
            downloadSizeBytes: 8_615_000_000,
            parameters: "27B",
            requiredRAM: 16.0
        ))
        #endif

        return models
    }()

    static var available: [MLXModelOption] {
        current + legacy.filter { MLXSwiftSettingsKeys.isInstalledLegacyModel($0.id) }
    }

    private static let legacy: [MLXModelOption] = [
        previous(MLXSwiftSettingsKeys.legacySmallModelId, "1.7B", "~470 MB", 470_000_000),
        previous(MLXSwiftSettingsKeys.legacyDefaultModelId, "4B", "~1.1 GB", 1_100_000_000),
        previous(MLXSwiftSettingsKeys.legacyLargeModelId, "8B", "~2.3 GB", 2_300_000_000),
        previous(MLXSwiftSettingsKeys.legacyMacModelId, "27B", "~8.5 GB", 8_520_000_000)
    ]

    private static func previous(_ id: String, _ size: String, _ label: String, _ bytes: Int64) -> MLXModelOption {
        MLXModelOption(
            id: id, displayName: "Bonsai \(size) (Legacy)",
            description: "Support will end in a future update. Deleted models can’t be downloaded again.",
            downloadSize: label, downloadSizeBytes: bytes, parameters: size,
            requiredRAM: MLXSwiftSettingsKeys.minimumRAMGB[id] ?? .infinity
        )
    }
}

// MARK: - MLX Swift Settings View

struct MLXSwiftSettingsView: View {
    @AppStorage(MLXProcessingMode.key) private var processingMode = MLXProcessingMode.platformDefault

    @AppStorage(MLXSwiftSettingsKeys.modelId) private var selected = MLXSwiftSettingsKeys.defaultModelId
    @AppStorage(SummaryThinkingLevel.storageKey) private var thinking = SummaryThinkingLevel.none.rawValue
    var onConfigurationChanged: (() -> Void)?

    var body: some View {
        MLXSettingsContent(
            profile: MLXSampling(
                modelID: selected,
                thinking: processingMode == .comprehensive && thinking == SummaryThinkingLevel.light.rawValue,
                defaults: nil
            ),
            onConfigurationChanged: onConfigurationChanged
        )
    }
}

private struct MLXSettingsContent: View {
    @AppStorage(MLXProcessingMode.key) private var mode = MLXProcessingMode.platformDefault
    let profile: MLXSampling
    @State private var showLegacyReminder = false
    #if os(macOS)
    @AppStorage(MLXSwiftSettingsKeys.draftEnabled) private var draftEnabled = false
    #endif

    var onConfigurationChanged: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    @AppStorage(MLXSwiftSettingsKeys.enabled) private var isEnabled = false
    @AppStorage(MLXSwiftSettingsKeys.modelId) private var modelId = MLXSwiftSettingsKeys.defaultModelId
    @AppStorage private var temperature: Double
    @AppStorage(MLXSwiftSettingsKeys.maxTokens) private var maxTokens = MLXSwiftSettingsKeys.defaultMaxTokens
    @AppStorage private var topK: Int
    @AppStorage private var topP: Double
    @AppStorage private var repetitionPenalty: Double

    @StateObject private var downloadManager = MLXSwiftDownloadManager.shared

    @State private var showingDeleteConfirmation = false
    @State private var modelToDelete: MLXModelOption?
    @State private var showingAdvancedSettings = false

    init(profile: MLXSampling, onConfigurationChanged: (() -> Void)?) {
        self.profile = profile
        _temperature = AppStorage(wrappedValue: profile.temperature, profile.prefix + MLXSwiftSettingsKeys.temperature)
        _topK = AppStorage(wrappedValue: profile.topK, profile.prefix + MLXSwiftSettingsKeys.topK)
        _topP = AppStorage(wrappedValue: profile.topP, profile.prefix + MLXSwiftSettingsKeys.topP)
        _repetitionPenalty = AppStorage(
            wrappedValue: profile.repetitionPenalty, profile.prefix + MLXSwiftSettingsKeys.repetitionPenalty
        )
        self.onConfigurationChanged = onConfigurationChanged
    }

    // MARK: - Body

    var body: some View {
        let isSupported = DeviceCapabilities.supportsMLX

        return Group {
            #if os(macOS)
            nativeMacContent(isSupported: isSupported)
            #else
            Form {
            // Info Section
            Section {
                if isSupported {
                    Text("Download a model from Hugging Face to summarize transcripts offline.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("MLX Swift requires Apple silicon and at least 4 GB of memory.")
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            // Model Selection Section
            Section("Model") {
                ForEach(visibleModels) { model in
                    modelRow(for: model)
                }
            }

            // Download Progress (if downloading or waiting for a cache sweep)
            if downloadManager.isDownloading || downloadManager.isDownloadQueued {
                Section("Download Progress") {
                    downloadProgressView
                }
            }

            // Model Status Section
            Section("Model Status") {
                modelStatusView
            }

            // Generation Settings
            Section { MLXModePicker(selection: $mode) }

            Section("Generation Settings") {
                temperatureSlider
            }

            // Advanced Settings
            Section {
                DisclosureGroup("Advanced Settings", isExpanded: $showingAdvancedSettings) {
                    advancedSettingsView
                }
            }
            }
            .scrollContentBackground(.hidden)
            .background(Color(.systemGroupedBackground))
            #endif
        }
        .settingsPaneNavigationTitle(AIEngineType.mlxSwift.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            #if !os(macOS)
            ToolbarItem(placement: .topBarTrailing) {
                SheetDoneButton {
                    dismiss()
                }
            }
            #endif
        }
        .alert("Delete Model?", isPresented: $showingDeleteConfirmation, presenting: modelToDelete) { model in
            Button("Delete", role: .destructive) {
                downloadManager.deleteModel(id: model.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { model in
            if MLXSwiftSettingsKeys.legacyIDs.contains(model.id) {
                Text("Deleting \(model.displayName) is permanent. You won’t be able to download it again.")
            } else {
                Text("Delete \(model.displayName) from this device? You can download it again later.")
            }
        }
        .alert("Older Bonsai Models", isPresented: $showLegacyReminder) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your older models are still installed. Support will end in a future update. "
                + "If you delete them, you won’t be able to download them again.")
        }
        .onChange(of: modelId) { _, newID in
            showLegacyReminder = MLXSwiftSettingsKeys.canDownload(newID)
                && MLXSwiftSettingsKeys.hasInstalledLegacyModels
            downloadManager.refreshModelStatus()
            onConfigurationChanged?()
        }
        .onAppear { downloadManager.refreshModelStatus() }
        .onChange(of: isEnabled) {
            onConfigurationChanged?()
        }
        .onChange(of: temperature) {
            onConfigurationChanged?()
        }
        .onChange(of: maxTokens) {
            onConfigurationChanged?()
        }
        .onChange(of: topK) {
            onConfigurationChanged?()
        }
        .onChange(of: topP) {
            onConfigurationChanged?()
        }
        .onChange(of: repetitionPenalty) {
            onConfigurationChanged?()
        }
    }

    #if os(macOS)
    private func nativeMacContent(isSupported: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                nativeMacHeader

                nativeSettingsCard(title: "Overview", systemImage: "cpu", tint: .indigo) {
                    Label {
                        Text(isSupported
                            ? "Download a model from Hugging Face to run it locally."
                            : "MLX Swift requires Apple silicon and at least 4 GB of memory.")
                    } icon: {
                        Image(systemName: isSupported ? "lock.shield.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(isSupported ? .green : .orange)
                    }
                    .font(.subheadline)
                }

                nativeSettingsCard(title: "Models", systemImage: "shippingbox", tint: .bisonActionForeground) {
                    ForEach(Array(visibleModels.enumerated()), id: \.element.id) { index, model in
                        if index > 0 {
                            Divider()
                        }
                        modelRow(for: model)
                    }
                }

                if downloadManager.isDownloading || downloadManager.isDownloadQueued {
                    nativeSettingsCard(title: "Download Progress",
                                       systemImage: "arrow.down.circle", tint: .bisonActionForeground) {
                        downloadProgressView
                    }
                }

                nativeSettingsCard(title: "Model Status", systemImage: "checkmark.seal", tint: .green) {
                    modelStatusView
                }

                MLXModePicker(selection: $mode)
                generationCard

                nativeSettingsCard(title: "Advanced", systemImage: "gearshape.2", tint: .secondary) {
                    DisclosureGroup("Advanced Generation Settings", isExpanded: $showingAdvancedSettings) {
                        VStack(alignment: .leading, spacing: 16) {
                            advancedSettingsView
                        }
                        .padding(.top, 14)
                    }
                }
            }
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity, alignment: .top)
            .padding(28)
        }
        .background(Color(.systemGroupedBackground))
    }

    private var generationCard: some View {
        nativeSettingsCard(title: "Generation", systemImage: "slider.horizontal.3", tint: .purple) {
            if modelId == MLXSwiftSettingsKeys.macModelId {
                draftSettings
            }
            if drafting {
                Text("Drafting uses temperature 0. Turn it off to adjust sampling.")
            } else {
                temperatureSlider
            }
        }
    }

    @ViewBuilder
    private var draftSettings: some View {
        if MLXSwiftSettingsKeys.supportsDraft(for: modelId, ramGB: DeviceCapabilities.totalRAMInGB) {
            Toggle("Use draft head", isOn: $draftEnabled)
                .disabled(downloadManager.isDownloading || downloadManager.isDownloadQueued)
                .onChange(of: draftEnabled) { _, enabled in
                    if enabled && downloadManager.isModelDownloaded && !BonsaiDraft.isInstalled {
                        downloadManager.startDownload()
                    }
                }
            Text("Adds 266 MB. Drafting uses temperature 0 with thinking off and falls back to standard "
                + "generation if memory is low. Speed varies by transcript.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if draftEnabled && downloadManager.isModelDownloaded && !BonsaiDraft.isInstalled {
                Button("Download Draft Head") { downloadManager.startDownload() }
                    .disabled(downloadManager.isDownloading || downloadManager.isDownloadQueued)
            }
        } else {
            Text("Optional drafting requires at least 24 GB of memory.").font(.caption)
        }
    }

    private var nativeMacHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(AIEngineType.mlxSwift.displayName)
                .font(.largeTitle.bold())
            Text("Private summarization optimized for Apple silicon.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private func nativeSettingsCard<Content: View>(
        title: String,
        systemImage: String,
        tint: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .foregroundStyle(tint)

            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }
    #endif

}

private extension MLXSettingsContent {
    // MARK: - Model Visibility

    private var visibleModels: [MLXModelOption] {
        let deviceRAM = DeviceCapabilities.totalRAMInGB
        return MLXModelOption.available.filter { deviceRAM >= $0.requiredRAM }
    }

    private var drafting: Bool {
        #if os(macOS)
        return modelId == MLXSwiftSettingsKeys.macModelId && BonsaiDraft.requested && BonsaiDraft.isInstalled
        #else
        return false
        #endif
    }

    private func contextSize(_ id: String) -> Int {
        let thinking = mode == .comprehensive && SummaryThinkingLevel.current == .light && !(id == modelId && drafting)
        return MLXSwiftSettingsKeys.contextSize(for: id, thinking: thinking)
    }

    // MARK: - Model Row

    @ViewBuilder
    private func modelRow(for model: MLXModelOption) -> some View {
        let isSelected = modelId == model.id
        let isDownloaded = isModelDownloaded(model)

        Button {
            if !isSelected && isModelDownloaded(model) {
                modelId = model.id
                isEnabled = true
                UserDefaults.standard.set(AIEngineType.mlxSwift.rawValue, forKey: "SelectedAIEngine")
                SummaryManager.shared.setEngine(AIEngineType.mlxSwift.rawValue)
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(model.displayName)
                                .font(.headline)

                            if isSelected && isDownloaded {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                    .font(.caption)
                            }
                        }

                        Text(isDownloaded && !isSelected && MLXSwiftSettingsKeys.canDownload(model.id)
                            ? "Downloaded. Select to use this model." : model.description)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }

                    Spacer()
                }

                HStack(spacing: 16) {
                    Label(model.downloadSize, systemImage: "arrow.down.circle")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    Label(model.parameters, systemImage: "cpu")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    Label("\(contextSize(model.id) / 1024)k context", systemImage: "text.alignleft")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.trailing, 36)
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            modelActionButton(for: model, isDownloaded: isDownloaded)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func modelActionButton(for model: MLXModelOption, isDownloaded: Bool) -> some View {
        if isDownloaded {
            Menu {
                Button(role: .destructive) {
                    modelToDelete = model
                    showingDeleteConfirmation = true
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .disabled(downloadManager.pendingModelID == model.id)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title2)
                    .foregroundColor(.bisonActionForeground)
            }
        } else if downloadManager.pendingModelID == model.id {
            // A queued download is cancellable too, and showing the arrow for it
            // made the row look untouched while the request sat waiting.
            Button {
                downloadManager.cancelDownload()
            } label: {
                Image(systemName: "xmark.circle")
                    .font(.title2)
                    .foregroundColor(.red)
            }
        } else if MLXSwiftSettingsKeys.canDownload(model.id) {
            Button {
                // Keep an installed selection working while a replacement downloads.
                if !downloadManager.isModelDownloaded {
                    modelId = model.id
                    downloadManager.refreshModelStatus()
                }
                downloadManager.startDownload(for: model.id)
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.title2)
                    .foregroundColor(.bisonActionForeground)
            }
            .disabled(downloadManager.isDownloading || downloadManager.isDownloadQueued)
        }
    }

    /// Check if a specific model is downloaded (independent of the currently selected model).
    private func isModelDownloaded(_ model: MLXModelOption) -> Bool {
        #if canImport(MLXLLM) && canImport(MLXLMCommon)
        return downloadManager.checkModelExists(modelId: model.id)
        #else
        return false
        #endif
    }

    // MARK: - Download Progress View

    @ViewBuilder
    private var downloadProgressView: some View {
        VStack(spacing: 12) {
            // A download requested during a cache sweep is queued rather than
            // started. It has no progress to report, so say what it is waiting on
            // instead of showing a 0% bar that never moves.
            Text(downloadManager.isDownloadQueued
                 ? "Queued: \(downloadManager.downloadDisplayName)"
                 : "Downloading \(downloadManager.downloadDisplayName)")
                .font(.subheadline)
                .fontWeight(.medium)

            if downloadManager.isDownloadQueued {
                ProgressView()
                    .progressViewStyle(.linear)
            } else {
                ProgressView(value: downloadManager.downloadProgress)
                    .progressViewStyle(.linear)

                Text("\(Int(downloadManager.downloadProgress * 100))%")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if let error = downloadManager.downloadError {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Button(downloadManager.isDownloadQueued ? "Cancel" : "Cancel Download") {
                downloadManager.cancelDownload()
            }
            .foregroundColor(.red)
        }
    }

    // MARK: - Model Status View

    /// Shown wherever the status is, not inside the download-progress section:
    /// a queued deletion sets neither `isDownloading` nor `isDownloadQueued`, so
    /// gating this on those flags hid it entirely and the model could vanish when
    /// maintenance finished with no prior indication.
    @ViewBuilder
    private var deferredMaintenanceNoticeView: some View {
        if let notice = downloadManager.deferredMaintenanceNotice {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "clock")
                    .foregroundColor(.orange)
                Text(notice)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var modelStatusView: some View {
        deferredMaintenanceNoticeView
        if let error = downloadManager.downloadError, !downloadManager.isDownloading {
            Text(error).foregroundStyle(.red)
        }
        if downloadManager.isModelDownloaded {
            HStack {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                VStack(alignment: .leading) {
                    Text("Ready")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Text("Using \(visibleModels.first { $0.id == modelId }?.displayName ?? "On-Device AI")")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } else {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                VStack(alignment: .leading) {
                    Text("No Model Downloaded")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Text("Download a model to use MLX Swift processing")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    // MARK: - Temperature Slider

    @ViewBuilder
    private var temperatureSlider: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Temperature")
                Spacer()
                Text(String(format: "%.2f", temperature))
                    .foregroundColor(.secondary)
            }

            Slider(value: $temperature, in: 0.0...1.0, step: 0.05)

            Text("Lower values produce more focused output, higher values more creative")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Advanced Settings

    @ViewBuilder
    private var advancedSettingsView: some View {
        // Context Size (automatically determined by device RAM)
        HStack {
            Text("Context Size")
            Spacer()
            Text("\(contextSize(modelId)) tokens")
                .foregroundColor(.secondary)
        }
        Text("The context window depends on device memory and the thinking setting.")
            .font(.caption2)
            .foregroundColor(.secondary)

        // Max Output Tokens
        Stepper(value: $maxTokens, in: 512...4096, step: 128) {
            HStack {
                Text("Max Output")
                Spacer()
                Text("\(maxTokens) tokens")
                    .foregroundColor(.secondary)
            }
        }

        if !drafting {
            // Top-K
            Stepper(value: $topK, in: 1...100, step: 5) {
                HStack {
                    Text("Top-K")
                    Spacer()
                    Text("\(topK)")
                        .foregroundColor(.secondary)
                }
            }

            // Top-P
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Top-P")
                    Spacer()
                    Text(String(format: "%.2f", topP))
                        .foregroundColor(.secondary)
                }
                Slider(value: $topP, in: 0.1...1.0, step: 0.05)
            }

            // Repeat Penalty
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Repeat Penalty")
                    Spacer()
                    Text(String(format: "%.2f", repetitionPenalty))
                        .foregroundColor(.secondary)
                }
                Slider(value: $repetitionPenalty, in: 1.0...2.0, step: 0.05)
            }
        }

        Button("Reset to Defaults") {
            temperature = profile.temperature
            maxTokens = MLXSwiftSettingsKeys.defaultMaxTokens
            topK = profile.topK
            topP = profile.topP
            repetitionPenalty = profile.repetitionPenalty
        }
        .foregroundColor(.bisonActionForeground)
    }
}

// MARK: - Preview

#Preview {
    NavigationStack {
        MLXSwiftSettingsView()
    }
}

//
//  OnDeviceAIDownloadView.swift
//  BisonNotes AI
//
//  Download confirmation view for on-device AI setup - downloads happen in background
//

import SwiftUI

struct OnDeviceAIDownloadView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var isPresented: Bool
    let onCancel: () -> Void

    @ObservedObject private var fluidAudioManager = FluidAudioManager.shared
    @ObservedObject private var mlxManager = MLXSwiftDownloadManager.shared

    // Model info
    private let parakeetVersion = FluidAudioModelInfo.selectedModelVersion
    private let mlxModel: MLXModelOption = {
        let stored = UserDefaults.standard.string(forKey: MLXSwiftSettingsKeys.modelId)
        let recommended = MLXSwiftSettingsKeys.supportedModelId(stored, forRAM: DeviceCapabilities.totalRAMInGB)
        if let installed = MLXModelOption.available.first(where: { $0.id == recommended }) {
            return installed
        }
        return MLXModelOption.current[0]
    }()

    private var totalDownloadSize: String {
        let totalBytes = (fluidAudioManager.isModelReady ? 0 : parakeetVersion.downloadSizeBytes)
            + (mlxManager.isModelDownloaded ? 0 : mlxModel.downloadSizeBytes)
        let totalGB = Double(totalBytes) / 1_000_000_000.0
        return String(format: "%.2f GB", totalGB)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    confirmationView
                }
                .padding(.horizontal, 24)
                .padding(.top, 24)
                .padding(.bottom, 40)
            }
            .navigationTitle("Download Models")
            .navigationBarTitleDisplayMode(.inline)
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 480)
        .presentationSizing(.page)
        #endif
        .onAppear {
            // Ensure MLX is configured to use the recommended model before checking download state.
            UserDefaults.standard.set(mlxModel.id, forKey: MLXSwiftSettingsKeys.modelId)
            mlxManager.refreshModelStatus()
        }
    }

    // MARK: - Confirmation View

    private var confirmationView: some View {
        VStack(spacing: 24) {
            VStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 60))
                    .foregroundColor(.bisonActionForeground)

                Text("Download Required Models")
                    .font(.title2)
                    .fontWeight(.bold)

                Text("Keep the app open while any missing models download.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 16) {
                // Parakeet transcription model info
                modelInfoCard(
                    name: "Fast Transcription",
                    description: "Parakeet \(parakeetVersion.displayName)",
                    size: fluidAudioManager.isModelReady ? "Installed" : formatSize(parakeetVersion.downloadSizeBytes),
                    icon: "waveform"
                )

                // MLX on-device AI model info
                modelInfoCard(
                    name: mlxModel.displayName,
                    description: "On-Device AI Summary Model",
                    size: mlxManager.isModelDownloaded ? "Installed" : formatSize(mlxModel.downloadSizeBytes),
                    icon: "brain"
                )
            }

            VStack(spacing: 12) {
                HStack {
                    Image(systemName: "wifi")
                        .foregroundColor(.bisonActionForeground)
                    Text("Total Download Size: \(totalDownloadSize)")
                        .font(.headline)
                }

                Text("⚠️ Recommended: Use Wi-Fi for faster download")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.orange.opacity(0.1))
                    )

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "exclamationmark.circle")
                            .foregroundColor(.bisonActionForeground)
                        Text("Keep this app open while downloading")
                            .font(.subheadline)
                            .fontWeight(.medium)
                    }

                    Text("Leaving the app or locking the screen can interrupt the download and force it to restart. Stay on this screen until both models finish, then you'll get a notification.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.bisonActionForeground.opacity(0.1))
                )
            }

            VStack(spacing: 12) {
                Button(action: startBackgroundDownloads) {
                    HStack {
                        Image(systemName: "arrow.down.circle.fill")
                        Text("Start Download")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.bisonPrimaryAction)
                    .foregroundColor(.white)
                    .cornerRadius(12)
                }

                Button(action: {
                    onCancel()
                    isPresented = false
                }) {
                    Text("Cancel")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color(.systemGray5))
                        .foregroundColor(.primary)
                        .cornerRadius(12)
                }
            }
            .padding(.top, 8)
        }
    }

    // MARK: - Helper Views

    private func modelInfoCard(name: String, description: String, size: String, icon: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(.bisonActionForeground)
                .frame(width: 40)

            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                    .font(.headline)
                Text(description)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            Text(size)
                .font(.subheadline)
                .fontWeight(.medium)
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(.systemGray6))
        )
    }

    // MARK: - Actions

    private func startBackgroundDownloads() {
        // Ensure MLX is pointed at the recommended model before starting downloads.
        UserDefaults.standard.set(mlxModel.id, forKey: MLXSwiftSettingsKeys.modelId)
        mlxManager.refreshModelStatus()

        let parakeetReady = fluidAudioManager.isModelReady
        let mlxReady = mlxManager.isModelDownloaded

        if !parakeetReady {
            Task {
                do {
                    AppLog.shared.summarization("OnDeviceAIDownload: Starting Parakeet download...", level: .debug)
                    try await fluidAudioManager.downloadAndPrepareModel()
                    // Only report success if the model is genuinely ready — a non-throwing
                    // return no longer implies completion (e.g. an awaited in-flight download).
                    if fluidAudioManager.isModelReady {
                        AppLog.shared.summarization("OnDeviceAIDownload: Parakeet download completed")
                    } else {
                        AppLog.shared.summarization("OnDeviceAIDownload: Parakeet download finished but model is not ready", level: .error)
                    }
                } catch {
                    AppLog.shared.summarization("OnDeviceAIDownload: Parakeet download error: \(error)", level: .error)
                }
            }
        } else {
            AppLog.shared.summarization("OnDeviceAIDownload: Parakeet model already downloaded", level: .debug)
        }

        if !mlxReady {
            AppLog.shared.summarization("OnDeviceAIDownload: Starting MLX \(mlxModel.displayName) download...", level: .debug)
            mlxManager.startDownload()
            // A cache sweep in flight queues the request instead of starting it.
            // Say so rather than reporting a download that has not begun; the
            // settings screen shows the queued state and offers a cancel button.
            if mlxManager.isDownloadQueued {
                AppLog.shared.summarization(
                    "OnDeviceAIDownload: MLX download queued behind cache maintenance; it starts when the sweep releases",
                    level: .debug
                )
            }
        } else {
            AppLog.shared.summarization("OnDeviceAIDownload: MLX model already downloaded", level: .debug)
        }

        // Close the view - downloads will continue in background
        isPresented = false
    }

    private func formatSize(_ bytes: Int64) -> String {
        let sizeInGB = Double(bytes) / 1_000_000_000.0
        if sizeInGB >= 1.0 {
            return String(format: "%.2f GB", sizeInGB)
        } else {
            let sizeInMB = Double(bytes) / 1_000_000.0
            return String(format: "%.0f MB", sizeInMB)
        }
    }
}

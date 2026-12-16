//
//  GoogleAIStudioSettingsView.swift
//  Audio Journal
//
//  Settings view for Google AI Studio configuration
//

import SwiftUI
import os.log

struct GoogleAIStudioSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @SecureStorage(KeychainSecretStore.googleAIStudioAPIKey) private var apiKey: String = ""
    @AppStorage(GoogleAIStudioModels.storageKey) private var savedModel = GoogleAIStudioModels.defaultID
    @AppStorage("googleAIStudioTemperature") private var temperature: Double = 0.1
    @AppStorage("googleAIStudioMaxTokens") private var maxTokens: Int = 4096
    @AppStorage("enableGoogleAIStudio") private var isEnabled: Bool = false

    @State private var showingAlert = false
    @State private var alertMessage = ""
    @State private var isTestingConnection = false

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.bisonnotes.app", category: "GoogleAIStudioSettings")

    let onConfigurationChanged: () -> Void

    private var selectedModel: String {
        GoogleAIStudioModels.resolvedID(savedModel)
    }

    private var modelSelection: Binding<String> {
        Binding(get: { selectedModel }, set: { savedModel = $0 })
    }

    var body: some View {
        PlatformSettingsNavigationStack {
            Form {
                Section(header: Text("API Configuration")) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("API Key")
                            .font(.headline)

                        SecureField("Enter your Google AI Studio API key", text: $apiKey)
                            .textFieldStyle(RoundedBorderTextFieldStyle())

                        Text("Get your API key from [Google AI Studio](https://aistudio.google.com/)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                Section(header: Text("Model Settings")) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Model")
                            .font(.headline)

                        Picker("Select Model", selection: modelSelection) {
                            ForEach(GoogleAIStudioModels.availableIDs, id: \.self) { model in
                                Text(model).tag(model)
                            }
                            if !GoogleAIStudioModels.availableIDs.contains(selectedModel) {
                                Text(selectedModel).tag(selectedModel)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())

                        if GoogleAIStudioModels.supportsTemperature(selectedModel) {
                            Text("Temperature: \(temperature, specifier: "%.1f")")
                                .font(.headline)

                            Slider(value: $temperature, in: 0.0...1.0, step: 0.1)
                                .accentColor(.bisonActionForeground)

                            Text("Controls randomness (0.0 = deterministic, 1.0 = very random)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        if selectedModel == GoogleAIStudioModels.defaultID {
                            Text("Hydrogen allows up to 65,536 tokens per request, including thinking.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            Text("Max Output Tokens: \(maxTokens)")
                                .font(.headline)

                            Stepper("", value: $maxTokens, in: 1000...8192, step: 512)
                                .labelsHidden()

                            Text("Maximum tokens in response (Gemini has 1M token context)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section(header: Text("Status")) {
                    if !apiKey.isEmpty {
                        HStack {
                            Text("API Key")
                            Spacer()
                            Text("✓ Set")
                                .foregroundColor(.green)
                        }
                    } else {
                        HStack {
                            Text("API Key")
                            Spacer()
                            Text("Not set")
                                .foregroundColor(.red)
                        }
                    }

                    HStack {
                        Text("Model")
                        Spacer()
                        Text(selectedModel)
                            .foregroundColor(.secondary)
                    }
                }

                Section {
                    Button(action: testConnection) {
                        HStack {
                            if isTestingConnection {
                                ProgressView()
                                    .scaleEffect(0.8)
                            } else {
                                Image(systemName: "network")
                            }
                            Text("Test Connection")
                        }
                    }
                    .disabled(apiKey.isEmpty || isTestingConnection)
                }
            }
            .nativeMacSettingsFormStyle()
            .scrollContentBackground(.hidden)
            .background(Color(.systemGroupedBackground))
            .settingsPaneNavigationTitle("Google AI Studio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
#if !os(macOS)
                ToolbarItem(placement: .navigationBarLeading) {
                    SheetCancelButton {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .navigationBarTrailing) {
                    SheetConfirmButton(title: "Save") {
                        saveSettings()
                    }
                    .disabled(apiKey.isEmpty)
                }
#endif
            }
            .alert("Connection Test", isPresented: $showingAlert) {
                Button("OK") { }
            } message: {
                Text(alertMessage)
            }
#if os(macOS)
            .onChange(of: apiKey) {
                onConfigurationChanged()
            }
            .onChange(of: selectedModel) {
                onConfigurationChanged()
            }
            .onChange(of: temperature) {
                onConfigurationChanged()
            }
            .onChange(of: maxTokens) {
                onConfigurationChanged()
            }
            .onChange(of: isEnabled) {
                onConfigurationChanged()
            }
#endif
        }
    }

    private func testConnection() {
        isTestingConnection = true

        Task {
            let service = GoogleAIStudioService()
            let isConnected = await service.testConnection()

            await MainActor.run {
                isTestingConnection = false
                alertMessage = isConnected ? "Connection successful!" : "Connection failed. Please check your API key and internet connection."
                showingAlert = true
            }
        }
    }

    private func saveSettings() {
        logger.info("Saving Google AI Studio settings")
        logger.info("API Key: \(apiKey.isEmpty ? "Not set" : "Set")")
        logger.info("Model: \(selectedModel)")
        logger.info("Temperature: \(temperature)")
        logger.info("Max Tokens: \(maxTokens)")
        logger.info("Enabled: \(isEnabled)")

        onConfigurationChanged()
        dismiss()
    }
}

#Preview {
    GoogleAIStudioSettingsView {
        // Preview callback
    }
}

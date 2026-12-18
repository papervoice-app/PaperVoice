import GeminiClient
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// "AI Model" settings: choose the answer engine for "Ask about this paper" and manage the Gemini API key.
struct AIModelSettingsView: View {
    @State private var settings = GeminiSettings.shared
    @State private var keyDraft = ""
    @State private var status: TestStatus = .idle
    @State private var confirmRemove = false

    private enum TestStatus: Equatable {
        case idle, testing, ok(Int), failed(String)
    }

    var body: some View {
        Form {
            Section {
                Picker("Answer engine", selection: $settings.engine) {
                    ForEach(AnswerEngine.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Answer engine")
            } footer: {
                Text("On-device keeps everything on this device. Gemini sends the paper text and your questions to Google.")
            }

            if settings.hasKey {
                Section {
                    Toggle("Recover equation LaTeX", isOn: $settings.recoverEquationLaTeX)
                } footer: {
                    Text("Sends a small image of each equation in imported PDFs to Gemini, so equations are typeset and read aloud correctly.")
                }
            }

            if settings.engine == .gemini {
                keySection
                if settings.hasKey {
                    modelSection
                    Section {
                        Toggle("Search the web", isOn: $settings.webSearch)
                    } footer: {
                        Text("Lets Gemini use Google Search for background beyond the paper. Web sources appear under each answer.")
                    }
                }
            }
        }
        .macFormLayout()
        .navigationTitle("AI Model")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if settings.engine == .gemini, settings.hasKey, settings.models.isEmpty { await testKey() }
        }
        .confirmationDialog("Remove the Gemini API key?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove Key", role: .destructive) {
                settings.removeKey()
                keyDraft = ""
                status = .idle
            }
        } message: {
            Text("Ask about this paper switches back to on-device.")
        }
    }

    // MARK: Sections

    private var keySection: some View {
        Section {
            if settings.hasKey {
                LabeledContent("API key", value: "Saved in Keychain")
            }
            HStack {
                SecureField(settings.hasKey ? "Replace key" : "Paste API key", text: $keyDraft)
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { Task { await saveAndTest() } }
                #if canImport(UIKit)
                Button("Paste") {
                    if let s = UIPasteboard.general.string { keyDraft = s.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
                .buttonStyle(.borderless)
                #endif
            }
            Button {
                Task { await saveAndTest() }
            } label: {
                HStack {
                    Text(keyDraft.isEmpty ? "Test Key" : "Save and Test Key")
                    Spacer()
                    if status == .testing { ProgressView() }
                }
            }
            .disabled(status == .testing || (keyDraft.isEmpty && !settings.hasKey))

            switch status {
            case .ok(let n):
                Label("Key works. \(n) models available.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            default:
                EmptyView()
            }

            if settings.hasKey {
                Button("Remove Key", role: .destructive) { confirmRemove = true }
            }
            Link(destination: GeminiEndpoint.apiKeyURL) {
                Label("Get a key from Google AI Studio", systemImage: "arrow.up.right.square")
            }
        } header: {
            Text("Gemini API key")
        } footer: {
            Text("The key is stored in this device's Keychain. It is not synced and is never saved with your papers.")
        }
    }

    private var modelSection: some View {
        Section {
            if settings.models.isEmpty {
                Text("Test the key to load the model list.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Model", selection: $settings.selectedModelID) {
                    Text("Newest Flash (\(GeminiModelCatalog.defaultModel(in: settings.models)?.displayName ?? "auto"))").tag("")
                    ForEach(settings.models) { m in
                        Text(m.displayName).tag(m.id)
                    }
                }
                .pickerStyle(.navigationLink)
            }
        } header: {
            Text("Model")
        } footer: {
            Text("Flash is fast and cheap. Pro reasons better on hard questions. The whole paper is sent as context, up to the model's input limit.")
        }
    }

    // MARK: Actions

    private func saveAndTest() async {
        if !keyDraft.isEmpty {
            guard settings.saveKey(keyDraft) else {
                status = .failed("Could not save the key to the Keychain.")
                return
            }
            keyDraft = ""
        }
        await testKey()
    }

    private func testKey() async {
        guard let key = settings.apiKey else { return }
        status = .testing
        do {
            let models = try await GeminiClient(apiKey: key).listModels()
            settings.updateModels(models)
            status = .ok(models.count)
        } catch let e as GeminiError {
            status = .failed(e.friendlyMessage)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }
}

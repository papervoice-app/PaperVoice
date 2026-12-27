import EquationRecovery
import GeminiClient
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// "AI Model" settings: choose the answer engine for "Ask about this paper" and manage the Gemini API key.
struct AIModelSettingsView: View {
    @State private var settings = GeminiSettings.shared
    @State private var modelStore = ModelStore.shared
    @State private var confirmDeleteModel = false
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

            Section {
                Toggle("Recover equation LaTeX", isOn: $settings.recoverEquationLaTeX)
            } footer: {
                Text("Reads each equation in imported PDFs from a small image of it, so equations are typeset and read aloud correctly.")
            }

            if settings.recoverEquationLaTeX {
                equationReaderSection
                equationModelSection
            }

            // Shown for any answer engine: a saved key can sort topics while answers stay on-device.
            if settings.hasKey {
                Section {
                    Toggle("Sort topics with Gemini", isOn: $settings.sortTopicsWithGemini)
                } header: {
                    Text("Topics")
                } footer: {
                    Text("Sends each paper's title, authors and abstract (or its first 1,500 characters) to Google. When this is off, topics are sorted on this device.")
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
            modelStore.importFromDropFolderIfPresent()
            modelStore.refresh()
            if settings.engine == .gemini, settings.hasKey, settings.models.isEmpty { await testKey() }
        }
        .confirmationDialog("Remove the Gemini API key?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove Key", role: .destructive) {
                settings.removeKey()
                keyDraft = ""
                status = .idle
            }
        } message: {
            Text("Ask about this paper switches back to on-device, and Gemini stops reading equations and sorting topics.")
        }
        .confirmationDialog("Delete the equation model?", isPresented: $confirmDeleteModel, titleVisibility: .visible) {
            Button("Delete Model", role: .destructive) { modelStore.delete() }
        } message: {
            Text("Equations are no longer read on this device until you install it again.")
        }
    }

    // MARK: Sections

    private var equationReaderBinding: Binding<EquationBackend> {
        Binding(get: { settings.effectiveEquationReader }, set: { settings.chooseEquationReader($0) })
    }

    private var equationReaderSection: some View {
        Section {
            Picker("Equation reader", selection: equationReaderBinding) {
                ForEach(EquationBackend.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } header: {
            Text("Equation reader")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("On Device keeps equation images on this device. Gemini sends them to Google.")
                if settings.effectiveEquationReader == .onDevice, !modelStore.isInstalled {
                    Text(settings.hasKey
                         ? "Install the equation model below to read equations on this device, or choose Gemini."
                         : "Install the equation model below to read equations on this device.")
                }
                if settings.effectiveEquationReader == .gemini, !settings.hasKey {
                    Text("Gemini needs an API key. Set the answer engine to Gemini above to add one.")
                }
            }
        }
    }

    private var equationModelSection: some View {
        Section {
            switch modelStore.activity {
            case .downloading(let fraction):
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Downloading \(modelStore.downloadingModel?.displayName ?? "model")…")
                        Spacer()
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    ProgressView(value: fraction)
                }
                Button("Cancel Download", role: .cancel) { modelStore.cancelDownload() }
            case .installing:
                HStack {
                    Text("Installing")
                    Spacer()
                    ProgressView()
                }
            case .idle:
                LabeledContent("Equation model") {
                    if let active = modelStore.activeEntry {
                        Text("\(active.model.displayName), \(ByteCountFormatter.string(fromByteCount: active.bytes, countStyle: .file))")
                    } else {
                        Text("Not installed")
                    }
                }
                if modelStore.installedModels.count > 1 {
                    Picker("Active model", selection: Binding(
                        get: { modelStore.selectedFolderName ?? "" },
                        set: { modelStore.selectModel(folderName: $0) }
                    )) {
                        ForEach(modelStore.installedModels) { entry in
                            Text("\(entry.model.displayName) (\(entry.folderName))").tag(entry.folderName)
                        }
                    }
                }
                ForEach([OnDeviceEquationModel.glmOCR, .uzhiLuma], id: \.self) { candidate in
                    let alreadyInstalled = modelStore.installedModels.contains { $0.model == candidate }
                    if !alreadyInstalled {
                        Button {
                            modelStore.downloadModel(candidate)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Download \(candidate.displayName)")
                                        .font(.body)
                                    Text(candidate == .glmOCR
                                         ? "Recommended for equation images · \(candidate.approximateSize)"
                                         : "#1 OmniDocBench v1.6 · Apache 2.0 · \(candidate.approximateSize)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.down.circle")
                                    .foregroundStyle(.tint)
                            }
                            .macRowPadding(5)
                        }
                    }
                }
                if modelStore.isInstalled {
                    Button("Delete Model", role: .destructive) { confirmDeleteModel = true }
                }
            }
            if let message = modelStore.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
        } header: {
            Text("On-device equation model")
        } footer: {
            if let active = modelStore.activeEntry {
                Text("\(active.model.displayName) reads equations offline. It uses \(active.model.memoryNote) of memory while running and unloads when idle. You can also drop another model folder into PaperVoice > Import.")
            } else {
                Text("Models download once from Hugging Face and stay on this device. You can also install manually by putting a model folder (GLM-OCR-4bit, Uzhi-OCR-Luma-3.1, or legacy MinerU2.5-Pro-4bit) in PaperVoice > Import.")
            }
        }
    }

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

private extension EquationBackend {
    var title: String {
        switch self {
        case .onDevice: "On Device"
        case .gemini: "Gemini"
        }
    }
}

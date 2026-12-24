import PaperModel
import SwiftUI
import UniformTypeIdentifiers

/// The contents of one Settings page.
struct SettingsPaneView: View {
    let pane: SettingsPane
    @Bindable var engineManager: SpeechEngineManager
    @Bindable var playback: PlaybackController
    @Bindable var libraryStore: LibraryStore
    var syncService: SyncService?

    @State private var showingFolderPicker = false
    @State private var folderPickerError: String?
    @State private var pendingDownloadChoice: VoiceEngineChoice?

    var body: some View {
        if pane == .assistant {
            AIModelSettingsView()
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            switch pane {
            case .voice: voiceEngineSection
            case .speech: speechRulesSection
            case .appearance: readerAppearanceSection
            case .topics: topicsSection
            case .sync: syncSection
            case .about: aboutSection
            case .assistant: EmptyView()
            }
        }
        .macFormLayout()
        .navigationTitle(pane.title)
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $showingFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first, let syncService else { return }
                do {
                    try syncService.setSyncFolder(url)
                    folderPickerError = nil
                    Task {
                        await syncService.sync(libraryStore: libraryStore)
                    }
                } catch {
                    folderPickerError = "Could not access folder: \(error.localizedDescription)"
                }
            case .failure(let error):
                folderPickerError = error.localizedDescription
            }
        }
        .confirmationDialog(
            pendingDownloadChoice.map { "\($0.shortName) isn't downloaded" } ?? "",
            isPresented: Binding(
                get: { pendingDownloadChoice != nil },
                set: { if !$0 { pendingDownloadChoice = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDownloadChoice
        ) { choice in
            Button("Download \(choice.shortName) (\(engineManager.estimatedDownloadSize(for: choice) ?? ""))") {
                Task { await engineManager.downloadModel(for: choice) }
            }
            Button("Not Now", role: .cancel) {}
        } message: { choice in
            Text("Until it is downloaded, playback uses the Apple voice. \(engineManager.engineStatusLine(choice)).\(choice == .pocket ? " Pocket TTS is by Kyutai and licensed CC BY 4.0." : "")")
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var voiceEngineSection: some View {
        Section {
            Picker("Voice", selection: voiceSelection) {
                ForEach([VoiceEngineChoice.kokoro, .pocket, .apple]) { choice in
                    let list = engineManager.voices(for: choice)
                    if !list.isEmpty {
                        Section {
                            ForEach(list) { voice in
                                Text(pickerLabel(choice: choice, voice: voice))
                                    .tag("\(choice.rawValue)|\(voice.id)")
                            }
                        } header: {
                            Text("\(choice.shortName): \(engineManager.engineStatusLine(choice))")
                        }
                    }
                }
            }
            .pickerStyle(.menu)

            selectedVoiceSummary

            Button {
                engineManager.previewVoice()
            } label: {
                let busy = engineManager.isSynthesizingPreview || engineManager.isPreviewingVoice
                Label(busy ? "Stop Preview" : "Preview Voice",
                      systemImage: busy ? "stop.fill" : "play.fill")
            }
            if let err = engineManager.previewError {
                Text(err).font(.caption).foregroundStyle(.red)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Speed")
                    Spacer()
                    Text(String(format: "%.2gx", engineManager.playbackSpeed))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(value: $engineManager.playbackSpeed, in: 0.75 ... 2.5, step: 0.05)
            }
            .macRowPadding()
        } footer: {
            Text("Neural voices run on-device after their model is downloaded, and nothing is downloaded until you choose one. Apple System voices are always available as a fallback.\n\nKokoro-82M by hexgrad (Apache-2.0). Pocket TTS by Kyutai (CC BY 4.0), converted to Core ML by FluidInference. Don't use either to imitate a real person's voice without their consent.")
        }

        Section {
            modelRow(.kokoro)
            modelRow(.pocket)
            appleRow
        } header: {
            Text("Neural Voice Models")
        } footer: {
            Text("Pocket TTS is experimental and uses more memory than Kokoro. If a model is missing, playback falls back to Kokoro, then to the Apple voice.")
        }
    }

    private func pickerLabel(choice: VoiceEngineChoice, voice: VoiceInfo) -> String {
        var text = engineManager.voiceLabel(engine: choice, voice: voice)
        let isSelected = engineManager.selectedEngineChoice == choice
            && engineManager.selectedVoiceID(for: choice) == voice.id
        // The selected value stays short; the summary under the picker says it isn't downloaded.
        if !isSelected, choice != .apple, !engineManager.isDownloaded(choice), !engineManager.isDownloading(for: choice) {
            text += " – Not downloaded"
        }
        return text
    }

    /// Secondary text under the picker: accent / gender and what the selected engine is like.
    @ViewBuilder
    private var selectedVoiceSummary: some View {
        let choice = engineManager.selectedEngineChoice
        let id = engineManager.selectedVoiceID(for: choice)
        if let voice = engineManager.voices(for: choice).first(where: { $0.id == id }) {
            VStack(alignment: .leading, spacing: 2) {
                if !voice.detail.isEmpty {
                    Text(voice.detail)
                }
                Text("\(choice.displayName): \(engineManager.engineStatusLine(choice))")
                if choice != .apple, !engineManager.isDownloaded(choice) {
                    Text("Not downloaded. Playback uses the Apple voice until you download it.")
                        .foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .macRowPadding(4)
        }
    }

    private var voiceSelection: Binding<String> {
        Binding(
            get: {
                let choice = engineManager.selectedEngineChoice
                return "\(choice.rawValue)|\(engineManager.selectedVoiceID(for: choice))"
            },
            set: { tag in
                let parts = tag.split(separator: "|", maxSplits: 1).map(String.init)
                guard parts.count == 2, let choice = VoiceEngineChoice(rawValue: parts[0]) else { return }
                engineManager.selectVoice(engine: choice, voiceID: parts[1])
                if choice != .apple, case .notInstalled = engineManager.state(for: choice) {
                    pendingDownloadChoice = choice
                }
            }
        )
    }

    private var appleRow: some View {
        VStack(alignment: .leading, spacing: macRowSpacing(2)) {
            #if targetEnvironment(macCatalyst)
            // Plain title with a trailing check so the text starts at the same x as the rows above.
            HStack {
                Text("Apple System Voices")
                Spacer()
                Image(systemName: "checkmark.circle.fill")
            }
            .foregroundStyle(.green)
            #else
            Label("Apple System Voices", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            #endif
            Text(engineManager.engineStatusLine(.apple))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .macRowPadding()
    }

    private func macRowSpacing(_ base: CGFloat) -> CGFloat {
        #if targetEnvironment(macCatalyst)
        return base + 3
        #else
        return base
        #endif
    }

    private func modelRow(_ choice: VoiceEngineChoice) -> some View {
        VStack(alignment: .leading, spacing: macRowSpacing(4)) {
            modelRowBody(choice)
            Text(engineManager.engineStatusLine(choice))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .macRowPadding()
    }

    @ViewBuilder
    private func modelRowBody(_ choice: VoiceEngineChoice) -> some View {
        let name = choice.shortName
        let size = engineManager.estimatedDownloadSize(for: choice) ?? ""
        switch engineManager.state(for: choice) {
        case .ready:
            #if targetEnvironment(macCatalyst)
            HStack {
                Text("\(name) Model Ready")
                Spacer()
                Image(systemName: "checkmark.circle.fill")
            }
            .foregroundStyle(.green)
            #else
            Label("\(name) Model Ready", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            #endif
        case .notInstalled:
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    #if targetEnvironment(macCatalyst)
                    Text("\(name) (\(size))")
                        .foregroundStyle(.secondary)
                    #else
                    Label("\(name) (\(size))", systemImage: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                    #endif
                    Spacer()
                    Button("Download") {
                        Task { await engineManager.downloadModel(for: choice) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                if let err = engineManager.downloadError(for: choice) {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
            }
        case .downloading(let progress):
            VStack(alignment: .leading, spacing: macRowSpacing(6)) {
                HStack {
                    Text("Downloading \(name)…")
                    Spacer()
                    Text("\(Int(progress * 100))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)
                ProgressView(value: progress)
            }
        case .unavailable(let reason):
            Label("\(name) Unavailable: \(reason)", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private var speechRulesSection: some View {
        Group {
            Section {
                Picker("Formulas", selection: $engineManager.speechSettings.formulaMode) {
                    Text("Explain").tag(FormulaReadingMode.explain)
                    Text("Read symbols").tag(FormulaReadingMode.literal)
                }

                if !engineManager.isAppleIntelligenceAvailable {
                    Label("Explanations need Apple Intelligence; reading symbols instead.", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Formulas")
            } footer: {
                Text("Explain describes formulas in plain words; Read symbols speaks each symbol.")
            }

            Section {
                Picker("Tables", selection: $engineManager.speechSettings.tableMode) {
                    Text("Summary").tag(TableReadingMode.summary)
                    Text("Caption only").tag(TableReadingMode.captionOnly)
                    Text("Every row").tag(TableReadingMode.rowByRow)
                }
            } header: {
                Text("Tables")
            } footer: {
                Text("Summary states the main finding; otherwise reads the caption or every row.")
            }

            Section {
                Toggle("Skip Citations", isOn: $engineManager.speechSettings.skipCitations)
                Toggle("Say Abbreviations as Words", isOn: $engineManager.speechSettings.expandAbbreviations)
                Toggle("Read Figure Captions", isOn: $engineManager.speechSettings.readFigureCaptions)
                Toggle("Read Footnotes", isOn: $engineManager.speechSettings.readFootnotes)
                Toggle("Read Code Blocks", isOn: $engineManager.speechSettings.readCode)
                Toggle("Read Acknowledgements", isOn: $engineManager.speechSettings.readAcknowledgements)
                Toggle("Read References", isOn: $engineManager.speechSettings.readReferences)
                Toggle("Read Appendix", isOn: $engineManager.speechSettings.readAppendix)
            } header: {
                Text("Content")
            } footer: {
                Text("Changes rebuild the reading script for the active paper while preserving your current section.")
            }
        }
    }

    private var topicsSection: some View {
        Section {
            TopicResortButton(libraryStore: libraryStore)
        } footer: {
            Text("Topics are assigned on this device with Apple Intelligence. When a Gemini API key is set, sorting uses Gemini instead and sends only titles, authors and abstracts (or the first 1,500 characters) to Google. Edit a paper's topics from its context menu; your edits are kept when topics are re-sorted.")
        }
    }

    @ViewBuilder
    private var syncSection: some View {
        if let syncService {
            Section {
                if let folderName = syncService.syncFolderName, syncService.isConfigured {
                    LabeledContent("Sync Folder") {
                        Text(folderName)
                            .foregroundStyle(.secondary)
                    }

                    if let lastSynced = syncService.lastSyncedAt {
                        LabeledContent("Last Synced") {
                            Text(lastSynced, style: .relative)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        Task { await syncService.sync(libraryStore: libraryStore) }
                    } label: {
                        HStack {
                            Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if syncService.isSyncing {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(syncService.isSyncing)

                    Button("Change Sync Folder…") {
                        showingFolderPicker = true
                    }

                    Button("Disconnect Sync Folder", role: .destructive) {
                        syncService.clearSyncFolder()
                    }
                } else {
                    Button {
                        showingFolderPicker = true
                    } label: {
                        Label("Choose Sync Folder…", systemImage: "folder.badge.plus")
                    }
                }

                if let error = folderPickerError ?? syncService.lastSyncError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } footer: {
                Text("Pick any folder in iCloud Drive or On My Device. Papers, collections, and reading progress sync without paid iCloud entitlements.")
            }
        }
    }

    private var aboutSection: some View {
        Section {
            LabeledContent("Version", value: appVersion)
            Link(destination: URL(string: "https://papervoice-app.github.io")!) {
                Label("Website", systemImage: "globe")
            }
            Link(destination: URL(string: "https://github.com/papervoice-app/PaperVoice")!) {
                Label("Source Code", systemImage: "chevron.left.forwardslash.chevron.right")
            }
            Link(destination: URL(string: "https://papervoice-app.github.io/privacy/")!) {
                Label("Privacy Policy", systemImage: "hand.raised")
            }
            Link(destination: URL(string: "https://github.com/papervoice-app/PaperVoice/blob/main/NOTICE")!) {
                Label("Acknowledgements", systemImage: "doc.text")
            }
        } footer: {
            Text("PaperVoice by Vijay A. Free and open source under the Apache License 2.0, with a condition against AI training.")
        }
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    private var readerAppearanceSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Text("Page Theme")
                ReaderThemePicker(selection: $engineManager.readerPreferences.theme, dimLight: $engineManager.readerPreferences.dimLight)
            }
            .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Font Size")
                    Spacer()
                    Text("\(Int(engineManager.readerPreferences.fontSize)) pt")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(value: $engineManager.readerPreferences.fontSize, in: 14 ... 28, step: 1)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Line Spacing")
                    Spacer()
                    Text("\(Int(engineManager.readerPreferences.lineSpacing)) pt")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Slider(value: $engineManager.readerPreferences.lineSpacing, in: 2 ... 14, step: 1)
            }
        }
    }
}

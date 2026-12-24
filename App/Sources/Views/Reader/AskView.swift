import GeminiClient
import PaperModel
import PaperQA
import SwiftUI

struct AskView: View {
    @Bindable var qaService: PaperQAService
    @Bindable var engineManager: SpeechEngineManager
    @Bindable var playback: PlaybackController

    @Binding var seededBlock: Block?
    let isSidePanel: Bool
    let onJumpToBlock: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draftQuestion: String = ""
    @FocusState private var isInputFocused: Bool
    @State private var showEngineSettings = false
    @State private var confirmingClear = false
    #if targetEnvironment(macCatalyst)
    @Environment(\.openWindow) private var openWindow
    #endif
    private var settings: GeminiSettings { GeminiSettings.shared }

    /// Mac gets roomier insets; iPhone and iPad keep the original values.
    private static var hInset: CGFloat {
        #if targetEnvironment(macCatalyst)
        18
        #else
        14
        #endif
    }

    private static var vInset: CGFloat {
        #if targetEnvironment(macCatalyst)
        16
        #else
        12
        #endif
    }

    var body: some View {
        Group {
            if isSidePanel {
                // The reader's side panel supplies the title, Clear and close controls.
                panelBody
                    .sheet(isPresented: $showEngineSettings) {
                        NavigationStack {
                            AIModelSettingsView()
                                .toolbar {
                                    ToolbarItem(placement: .confirmationAction) {
                                        Button("Done") { showEngineSettings = false }
                                    }
                                }
                        }
                    }
            } else {
                NavigationStack {
                    panelBody
                        .navigationTitle("Ask Paper")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            if !qaService.messages.isEmpty {
                                ToolbarItem(placement: .topBarLeading) {
                                    Button("Clear", role: .destructive) {
                                        confirmingClear = true
                                    }
                                    .confirmationDialog("Clear this conversation?", isPresented: $confirmingClear, titleVisibility: .visible) {
                                        Button("Clear", role: .destructive) { qaService.clearConversation() }
                                        Button("Cancel", role: .cancel) {}
                                    } message: {
                                        Text("All questions and answers for this paper are removed.")
                                    }
                                }
                            }
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") {
                                    dismiss()
                                }
                            }
                        }
                        // Pushed inside this sheet rather than stacking a second one on top.
                        .navigationDestination(isPresented: $showEngineSettings) { AIModelSettingsView() }
                }
            }
        }
        .onDisappear {
            qaService.stopSpeaking(resumePaperIfNeeded: true)
            // Closing the panel cancels an in-flight Gemini request (and its network stream).
            if qaService.isGenerating { qaService.stopGenerating() }
        }
    }

    private func openEngineSettings() {
        #if targetEnvironment(macCatalyst)
        MacSettingsWindow.open(using: openWindow, pane: .assistant)
        #else
        showEngineSettings = true
        #endif
    }

    private var panelBody: some View {
        VStack(spacing: 0) {
            if let unavailable = qaService.availabilityState.reasonText, !settings.isGeminiActive {
                availabilityBanner(reason: unavailable)
            }

            if let speechErr = qaService.speechError {
                speechErrorBanner(speechErr)
            }

            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if qaService.messages.isEmpty {
                            emptyStateView
                        } else {
                            ForEach(qaService.messages) { message in
                                messageRow(message)
                                    .id(message.id)
                            }
                        }
                    }
                    .padding(.horizontal, Self.hInset)
                    .padding(.vertical, Self.vInset)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: qaService.messages.count) { _, _ in
                    scrollToLatest(proxy: scrollProxy)
                }
                .onChange(of: qaService.messages.last?.text) { _, _ in
                    scrollToLatest(proxy: scrollProxy)
                }
            }

            Divider()

            composerArea
        }
    }

    // MARK: - Subviews

    private func availabilityBanner(reason: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.orange)
                .font(.subheadline)
            Text("\(reason) Answers will show the top matching paper excerpts.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.hInset)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
    }

    private func speechErrorBanner(_ error: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "speaker.slash.fill")
                .foregroundStyle(.red)
                .font(.caption)
            Text(error)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
            Button("Dismiss") {
                qaService.speechError = nil
            }
            .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, Self.hInset)
        .padding(.vertical, 6)
        .background(Color.red.opacity(0.10))
    }

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Label("Ask about this paper", systemImage: "sparkles")
                    .font(.headline)
                Text("Answers are grounded only in the open paper with citations that jump to the source.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)

            if seededBlock != nil {
                seededStarterRow
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Suggested questions")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                ForEach(PaperQAService.starterQuestions, id: \.self) { question in
                    Button {
                        submit(question: question)
                    } label: {
                        HStack {
                            Text(question)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            Spacer()
                            Image(systemName: "arrow.up.circle")
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color(.secondarySystemBackground))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var seededStarterRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Quick prompts for selection")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            HStack(spacing: 8) {
                ForEach(["Explain this", "Summarize key point", "What does this show?"], id: \.self) { prompt in
                    Button(prompt) {
                        submit(question: prompt)
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                    .foregroundStyle(Color.accentColor)
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ message: QAMessage) -> some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 4) {
                    if let pinned = message.pinnedBlockLabel {
                        Label("Focused on \(pinned)", systemImage: "scope")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    Text(message.text)
                        .font(.body)
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, Self.hInset)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.accentColor)
                )
            }
        } else {
            HStack {
                VStack(alignment: .leading, spacing: 8) {
                    if message.isStreaming && message.text.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(message.engineLabel != nil
                                 ? (settings.webSearch ? "Reading paper & searching the web…" : "Reading paper & thinking…")
                                 : "Searching paper & thinking…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    } else {
                        answerTextView(for: message)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .environment(\.openURL, OpenURLAction { url in
                                if url.scheme == "papervoice-cite",
                                   let host = url.host,
                                   let index = Int(host),
                                   let source = message.sources.first(where: { $0.index == index }) {
                                    jump(to: source)
                                    return .handled
                                }
                                return .systemAction
                            })
                    }

                    if !message.isStreaming {
                        let citedSources = resolvedCitationChips(for: message)
                        if !citedSources.isEmpty {
                            citationChipsView(citedSources)
                        }
                        if !message.webSources.isEmpty {
                            webSourcesView(message.webSources)
                        }
                        if message.offersOnDeviceRetry {
                            Button {
                                qaService.retryOnDevice()
                            } label: {
                                Label("Use on-device instead", systemImage: "iphone")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button("Gemini settings") { openEngineSettings() }
                                .font(.caption)
                        }
                        if let label = message.engineLabel, !message.offersOnDeviceRetry {
                            Text("Answered by \(label)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }

                        if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            HStack(spacing: 12) {
                                let isSpeakingThis = qaService.speakingMessageID == message.id
                                Button {
                                    qaService.toggleSpeak(
                                        message: message,
                                        engineManager: engineManager,
                                        playback: playback
                                    )
                                } label: {
                                    if isSpeakingThis && qaService.isSynthesizingSpeech {
                                        Label("Preparing…", systemImage: "waveform")
                                    } else if isSpeakingThis {
                                        Label("Stop", systemImage: "stop.fill")
                                    } else {
                                        Label("Read aloud", systemImage: "speaker.wave.2")
                                    }
                                }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(isSpeakingThis ? Color.red : Color.accentColor)
                                .buttonStyle(.plain)

                                Spacer()
                            }
                            .padding(.top, 2)
                        }
                    }
                }
                .padding(.horizontal, Self.hInset)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                )
                Spacer(minLength: 24)
            }
        }
    }

    private func answerTextView(for message: QAMessage) -> Text {
        let segments = CitationParser.parseSegments(in: message.text, sources: message.sources)
        var attributed = AttributedString()
        for segment in segments {
            switch segment {
            case .text(let str):
                attributed.append(AttributedString(str))
            case .citation(let number, _):
                var chip = AttributedString("[\(number)]")
                chip.link = URL(string: "papervoice-cite://\(number)")
                chip.foregroundColor = .accentColor
                chip.font = .callout.weight(.semibold)
                attributed.append(chip)
            }
        }
        return Text(attributed)
    }

    private func resolvedCitationChips(for message: QAMessage) -> [CitationSource] {
        let inline = CitationParser.extractCitations(from: message.text, sources: message.sources)
        if !inline.isEmpty {
            return inline.sorted { $0.index < $1.index }
        }
        if message.isExtractiveFallback {
            return message.sources
        }
        return []
    }

    private func webSourcesView(_ sources: [WebSource]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Web")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(sources) { source in
                        if let url = source.url {
                            Link(destination: url) {
                                HStack(spacing: 4) {
                                    Image(systemName: "globe")
                                    Text(source.title)
                                        .lineLimit(1)
                                }
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color(.tertiarySystemBackground)))
                                .overlay(Capsule().stroke(Color.secondary.opacity(0.3), lineWidth: 1))
                            }
                            .accessibilityLabel("Open web source \(source.title)")
                        }
                    }
                }
            }
        }
    }

    private var engineBar: some View {
        HStack(spacing: 8) {
            Menu {
                Picker("Answer engine", selection: Bindable(settings).engine) {
                    ForEach(AnswerEngine.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if settings.engine == .gemini {
                    Toggle("Search the web", isOn: Bindable(settings).webSearch)
                }
                Divider()
                Button("AI model settings…", systemImage: "gearshape") { openEngineSettings() }
            } label: {
                Label(
                    settings.engine == .gemini
                        ? settings.resolvedModel.displayName + (settings.webSearch ? " · Web" : "")
                        : "On-device",
                    systemImage: settings.engine == .gemini ? "sparkles" : "iphone"
                )
                .font(.caption.weight(.medium))
                .lineLimit(1)
            }
            if settings.engine == .gemini && !settings.hasKey {
                Text("Add an API key")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Spacer()
        }
    }

    private func citationChipsView(_ sources: [CitationSource]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(sources) { source in
                    Button {
                        jump(to: source)
                    } label: {
                        HStack(spacing: 4) {
                            Text("[\(source.index)]")
                                .fontWeight(.bold)
                                .foregroundStyle(Color.accentColor)
                            Text(source.sectionLabel)
                                .lineLimit(1)
                            if let page = source.pageIndex {
                                Text("· p.\(page + 1)")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(Color(.tertiarySystemBackground))
                        )
                        .overlay(
                            Capsule()
                                .stroke(Color.accentColor.opacity(0.25), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Jump to citation \(source.index), \(source.sectionLabel)")
                }
            }
        }
    }

    private var composerArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            engineBar
            if let seededBlock {
                HStack(spacing: 8) {
                    Image(systemName: "scope")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("Focused on \(PaperQAService.blockDisplayLabel(seededBlock))")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Button {
                        self.seededBlock = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear focused block")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.accentColor.opacity(0.10))
                )
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Ask about this paper…", text: $draftQuestion, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .focused($isInputFocused)
                    .submitLabel(.send)
                    .onSubmit {
                        submitCurrentDraft()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color(.secondarySystemBackground))
                    )

                if qaService.isGenerating {
                    Button {
                        qaService.stopGenerating()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.red)
                    }
                    .accessibilityLabel("Stop generating")
                } else {
                    Button {
                        submitCurrentDraft()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title2)
                            .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.4))
                    }
                    .disabled(!canSend)
                    .accessibilityLabel("Send question")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(.systemBackground))
    }

    private var canSend: Bool {
        !draftQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submitCurrentDraft() {
        let text = draftQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draftQuestion = ""
        submit(question: text)
    }

    private func submit(question: String) {
        let pinned = seededBlock
        seededBlock = nil
        isInputFocused = false
        qaService.ask(question: question, pinnedBlock: pinned)
    }

    private func jump(to source: CitationSource) {
        if !isSidePanel {
            dismiss()
        }
        onJumpToBlock(source.primaryBlockID)
    }

    private func scrollToLatest(proxy: ScrollViewProxy) {
        guard let lastID = qaService.messages.last?.id else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo(lastID, anchor: .bottom)
        }
    }
}

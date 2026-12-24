import SwiftUI

/// One page of Settings. Other screens link straight to the page they mean.
enum SettingsPane: String, CaseIterable, Identifiable, Hashable {
    case voice
    case speech
    case appearance
    case assistant
    case topics
    case sync
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .voice: "Voice & Speed"
        case .speech: "What's Read Aloud"
        case .appearance: "Page Appearance"
        case .assistant: "AI Model"
        case .topics: "Topics"
        case .sync: "Sync"
        case .about: "About"
        }
    }

    var systemImage: String {
        switch self {
        case .voice: "speaker.wave.2"
        case .speech: "text.bubble"
        case .appearance: "textformat.size"
        case .assistant: "sparkles"
        case .topics: "square.stack.3d.up"
        case .sync: "arrow.triangle.2.circlepath"
        case .about: "info.circle"
        }
    }

    static let groups: [[SettingsPane]] = [
        [.voice, .speech, .appearance],
        [.assistant, .topics, .sync],
        [.about]
    ]
}

/// The Settings sheet on iPhone and iPad: a list of pages, optionally opened on one of them.
struct SettingsScreen: View {
    let engineManager: SpeechEngineManager
    let playback: PlaybackController
    let libraryStore: LibraryStore
    var syncService: SyncService?

    @Environment(\.dismiss) private var dismiss
    @State private var path: [SettingsPane]

    init(
        engineManager: SpeechEngineManager,
        playback: PlaybackController,
        libraryStore: LibraryStore,
        syncService: SyncService? = nil,
        initialPane: SettingsPane? = nil
    ) {
        self.engineManager = engineManager
        self.playback = playback
        self.libraryStore = libraryStore
        self.syncService = syncService
        _path = State(initialValue: initialPane.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(SettingsPane.groups, id: \.self) { group in
                    Section {
                        ForEach(group.filter { $0 != .sync || syncService != nil }) { pane in
                            NavigationLink(value: pane) {
                                LabeledContent {
                                    Text(summary(of: pane))
                                        .lineLimit(1)
                                } label: {
                                    Label(pane.title, systemImage: pane.systemImage)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { doneButton }
            .navigationDestination(for: SettingsPane.self) { pane in
                SettingsPaneView(
                    pane: pane,
                    engineManager: engineManager,
                    playback: playback,
                    libraryStore: libraryStore,
                    syncService: syncService
                )
                .toolbar { doneButton }
            }
        }
        .appliesSpeechSettings(engineManager: engineManager, playback: playback)
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }

    private var doneButton: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
        }
    }

    /// The current choice, so the common question ("which voice is it?") needs no tap.
    private func summary(of pane: SettingsPane) -> String {
        switch pane {
        case .voice:
            let choice = engineManager.selectedEngineChoice
            let id = engineManager.selectedVoiceID(for: choice)
            return engineManager.voices(for: choice).first { $0.id == id }?.baseName ?? choice.shortName
        case .appearance:
            return engineManager.readerPreferences.theme.displayName
        case .assistant:
            let settings = GeminiSettings.shared
            return settings.isGeminiActive ? "Gemini" : AnswerEngine.onDevice.title
        case .sync:
            guard let syncService, syncService.isConfigured else { return "Off" }
            return syncService.syncFolderName ?? "On"
        case .speech, .topics, .about:
            return ""
        }
    }
}

/// Applies speech changes to the loaded paper. Attached to the whole Settings screen, so it keeps
/// working whichever page is on top.
private struct SpeechSettingsApplier: ViewModifier {
    let engineManager: SpeechEngineManager
    let playback: PlaybackController

    func body(content: Content) -> some View {
        content
            .onChange(of: engineManager.speechSettings) { _, _ in
                Task { await playback.rebuildScriptForSettingsChange() }
            }
            .onChange(of: engineManager.playbackSpeed) { _, newSpeed in
                if abs(playback.speed - newSpeed) > 0.005 {
                    playback.speed = newSpeed
                }
            }
            .task { await engineManager.refreshStates() }
    }
}

extension View {
    func appliesSpeechSettings(engineManager: SpeechEngineManager, playback: PlaybackController) -> some View {
        modifier(SpeechSettingsApplier(engineManager: engineManager, playback: playback))
    }
}

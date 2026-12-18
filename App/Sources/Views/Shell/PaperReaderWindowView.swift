import PaperModel
import SwiftUI

struct PaperReaderWindowView: View {
    let paperID: UUID?
    @Bindable var libraryStore: LibraryStore
    @Bindable var engineManager: SpeechEngineManager
    @Bindable var playback: PlaybackController
    @Bindable var syncService: SyncService

    @State private var activityPaperID: UUID?
    @State private var showingFileImporter = false
    @State private var importError: String?

    private var resolvedPaperID: UUID? {
        activityPaperID ?? paperID
    }

    private var resolvedPaper: Paper? {
        guard let resolvedPaperID else { return nil }
        return libraryStore.papers.first(where: { $0.id == resolvedPaperID })
    }

    private var showMiniPlayer: Bool {
        playback.paper != nil && !playback.utterances.isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                if let paper = resolvedPaper {
                    ReaderView(
                        paper: paper,
                        autoStartPlayback: false,
                        libraryStore: libraryStore,
                        engineManager: engineManager,
                        playback: playback,
                        syncService: syncService
                    )
                    .id(paper.id)
                } else {
                    ZStack(alignment: .bottom) {
                        ContentUnavailableView(
                            "Paper Unavailable",
                            systemImage: "doc.questionmark",
                            description: Text("This paper may have been deleted or has not finished syncing.")
                        )
                        if showMiniPlayer {
                            MiniPlayerBar(playback: playback)
                        }
                    }
                }
            }
        }
        #if targetEnvironment(macCatalyst)
        .macWindowChrome(minimumSize: CGSize(width: 640, height: 480), tracksFullScreen: true)
        #endif
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.pdf, .papervoicePaper, .epubBook],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                libraryStore.enqueueImports(urls: urls)
            case .failure(let error):
                importError = error.localizedDescription
            }
        }
        .alert("Import Error", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        .onContinueUserActivity(PaperDragConstants.openPaperActivityType) { activity in
            if let extracted = PaperDragConstants.extractPaperID(from: activity) {
                activityPaperID = extracted
            }
        }
        .focusedSceneValue(\.windowCommandActions, WindowCommandActions(
            openImporter: { showingFileImporter = true },
            focusSearch: nil,
            setLayoutMode: nil,
            currentLayoutMode: nil,
            hasActiveSheet: false,
            dismissActiveSheet: nil,
            openSelectedInNewWindow: nil
        ))
    }
}

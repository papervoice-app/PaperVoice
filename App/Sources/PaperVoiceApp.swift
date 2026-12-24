import PaperModel
import SwiftUI

@main
struct PaperVoiceApp: App {
    @State private var libraryStore = LibraryStore()
    @State private var engineManager = SpeechEngineManager()
    @State private var playbackController = PlaybackController()
    @State private var syncService = SyncService()
    @State private var didRunInitialSetup = false

    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MainWindowRootView(
                libraryStore: libraryStore,
                engineManager: engineManager,
                playback: playbackController,
                syncService: syncService,
                performInitialLaunchIfNeeded: performInitialLaunchIfNeeded
            )
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    GeminiSettings.shared.importKeyFileIfPresent()
                    ModelStore.shared.importFromDropFolderIfPresent()
            libraryStore.importFromDropFolder()
            libraryStore.topicService.backfillMissing()
            libraryStore.equationService.backfill()
            #if DEBUG && targetEnvironment(simulator)
            if UserDefaults.standard.bool(forKey: "resortTopics") { libraryStore.topicService.resortAll() }
            #endif
                    Task {
                        await syncService.syncIfConfigured(libraryStore: libraryStore)
                    }
                }
            }
            #if targetEnvironment(macCatalyst)
            .macWindowChrome(tracksFullScreen: true, showsTitle: false)
            #endif
            .onOpenURL { url in
                if let text = LinkImportService.linkText(from: url) {
                    LinkImportService.shared.pendingLinkText = text
                } else {
                    libraryStore.enqueueImports(urls: [url])
                }
            }
        }
        #if !targetEnvironment(macCatalyst)
        .backgroundTask(.urlSession(ModelStore.sessionIdentifier)) {
            await ModelStore.shared.reconnectBackgroundSession()
        }
        #endif
        .commands {
            PaperVoiceCommands(
                engineManager: engineManager,
                playback: playbackController
            )
        }

        WindowGroup("Paper", id: "paper-reader", for: UUID.self) { $paperID in
            PaperReaderWindowView(
                paperID: paperID,
                libraryStore: libraryStore,
                engineManager: engineManager,
                playback: playbackController,
                syncService: syncService
            )
        }
        .handlesExternalEvents(matching: [PaperDragConstants.openPaperActivityType])

        #if targetEnvironment(macCatalyst)
        WindowGroup("Settings", id: "settings") {
            MacSettingsWindowView(
                engineManager: engineManager,
                playback: playbackController,
                libraryStore: libraryStore,
                syncService: syncService
            )
        }
        #endif
    }

    @MainActor
    private func performInitialLaunchIfNeeded(openPaper: @escaping @MainActor (Paper, Bool) -> Void) {
        guard !didRunInitialSetup else { return }
        didRunInitialSetup = true

        libraryStore.onLibraryMutated = {
            Task {
                await syncService.syncIfConfigured(libraryStore: libraryStore)
            }
        }

        // Listing the system voices can block for a long time, so sync and imports don't wait for it.
        Task { await engineManager.refreshStates() }

        Task {
            await syncService.syncIfConfigured(libraryStore: libraryStore)
            GeminiSettings.shared.importKeyFileIfPresent()
            ModelStore.shared.importFromDropFolderIfPresent()
            libraryStore.importFromDropFolder()
            #if DEBUG || MINERU_SELFTEST
            await MinerUSelfTest.runIfRequested()
            #endif
            #if DEBUG && targetEnvironment(simulator)
            // Simulator testing: `simctl launch <dev> local.papervoice.app -importPaths a.pdf:b.pdf`
            if let raw = UserDefaults.standard.string(forKey: "importPaths") {
                let urls = raw.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
                libraryStore.enqueueImports(urls: urls)
            }
            // `-loadPlayback <title substring>` loads a paper into the player without opening it (mini player shots).
            if let needle = UserDefaults.standard.string(forKey: "loadPlayback"),
               let paper = libraryStore.papers.first(where: { $0.title.localizedCaseInsensitiveContains(needle) }) {
                await playbackController.load(paper: paper, libraryStore: libraryStore, engineManager: engineManager)
            }
            // `-deletePaper <title substring>` and `-restoreDeleted YES` exercise Recently Deleted.
            if let needle = UserDefaults.standard.string(forKey: "deletePaper"),
               let paper = libraryStore.papers.first(where: { $0.title.localizedCaseInsensitiveContains(needle) }) {
                libraryStore.delete(paper: paper)
            }
            if UserDefaults.standard.bool(forKey: "restoreDeleted") {
                libraryStore.recentlyDeleted.forEach { libraryStore.restore($0) }
            }
            // `-openPaper <title substring>` opens the reader; add `-autoPlay YES` to start speech.
            if let needle = UserDefaults.standard.string(forKey: "openPaper"),
               let paper = libraryStore.papers.first(where: { $0.title.localizedCaseInsensitiveContains(needle) }) {
                let autoPlay = UserDefaults.standard.bool(forKey: "autoPlay")
                openPaper(paper, autoPlay)
            }
            #endif
        }
    }
}

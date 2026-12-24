import PaperModel
import SwiftUI

struct MainWindowRootView: View {
    @Bindable var libraryStore: LibraryStore
    @Bindable var engineManager: SpeechEngineManager
    @Bindable var playback: PlaybackController
    @Bindable var syncService: SyncService
    let performInitialLaunchIfNeeded: @MainActor (@escaping @MainActor (Paper, Bool) -> Void) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.openWindow) private var openWindow
    @Environment(\.macWindowIsFullScreen) private var macWindowIsFullScreen
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var navigationPath: [PaperNavigationTarget] = []
    @State private var sidebarSelection: SidebarDestination? = .all
    @State private var selectedPaperID: UUID?
    @State private var autoPlayPaperID: UUID?
    @State private var initialJumpBlockID: String?
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .content
    @State private var columnVisibilityBeforeFullScreen: NavigationSplitViewVisibility?
    @State private var columnVisibilityBeforeSidePanel: NavigationSplitViewVisibility?
    /// iPad library stack: the library at the root, then topics and the reader pushed over it.
    @State private var detailPath: [DetailRoute] = []
    /// The columns the reader last showed while open; saved when the reader closes by going back.
    @State private var readerColumnsWhileReading: Bool?
    @State private var closingReaderFromSidebar = false
    /// Whether the reader keeps the sidebar visible. Off by default, as in Books: a paper gets the
    /// whole width; the sidebar button brings the library back.
    @AppStorage("readerShowsSidebar") private var readerShowsSidebar = false

    @State private var compactTab: CompactTab = MainWindowRootView.initialCompactTab()
    @State private var showingSettings = false
    @State private var showingNewCollectionAlert = false
    @State private var newCollectionName = ""
    @State private var renameTargetCollection: PaperCollection?
    @State private var renameCollectionText = ""
    @State private var externalImportTrigger = false
    @State private var externalSearchTrigger = false
    @State private var externalDismissSheetTrigger = false
    @State private var hasActiveLibrarySheet = false

    @AppStorage("libraryLayoutMode") private var layoutModeRaw: String = LibraryLayoutMode.grid.rawValue

    private var currentLayoutMode: LibraryLayoutMode {
        LibraryLayoutMode(rawValue: layoutModeRaw) ?? .grid
    }

    private var activeLibraryFilter: LibraryFilter {
        sidebarSelection?.libraryFilter ?? .all
    }

    private var selectedPaper: Paper? {
        guard let selectedPaperID else { return nil }
        return libraryStore.papers.first(where: { $0.id == selectedPaperID })
    }

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                #if targetEnvironment(macCatalyst)
                regularSplitShell
                #else
                padSplitShell
                #endif
            } else {
                compactStackShell
            }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsScreen(
                engineManager: engineManager,
                playback: playback,
                libraryStore: libraryStore,
                syncService: syncService
            )
        }
        .alert("New Collection", isPresented: $showingNewCollectionAlert) {
            TextField("e.g. Security, Transformers", text: $newCollectionName)
            Button("Create") {
                if let created = libraryStore.createCollection(name: newCollectionName) {
                    sidebarSelection = .collection(created.id)
                }
                newCollectionName = ""
            }
            Button("Cancel", role: .cancel) {
                newCollectionName = ""
            }
        }
        .alert("Rename Collection", isPresented: Binding(
            get: { renameTargetCollection != nil },
            set: { if !$0 { renameTargetCollection = nil } }
        )) {
            TextField("Collection name", text: $renameCollectionText)
            Button("Save") {
                if let col = renameTargetCollection {
                    libraryStore.renameCollection(col.id, to: renameCollectionText)
                }
                renameTargetCollection = nil
            }
            Button("Cancel", role: .cancel) {
                renameTargetCollection = nil
            }
        }
        .onChange(of: horizontalSizeClass) { oldSize, newSize in
            syncNavigationForSizeClassChange(from: oldSize, to: newSize)
        }
        .onChange(of: libraryStore.papers) { _, papers in
            if let id = selectedPaperID, !papers.contains(where: { $0.id == id }) {
                selectedPaperID = nil
                autoPlayPaperID = nil
            }
            detailPath.removeAll { route in
                guard let id = route.readerTarget?.paperID else { return false }
                return !papers.contains(where: { $0.id == id })
            }
        }
        .onContinueUserActivity(PaperDragConstants.openPaperActivityType) { activity in
            if let paperID = PaperDragConstants.extractPaperID(from: activity) {
                openPaperInCurrentWindow(paperID: paperID, autoPlay: false)
            }
        }
        .focusedSceneValue(\.windowCommandActions, WindowCommandActions(
            openImporter: {
                withLibraryVisible { externalImportTrigger.toggle() }
            },
            focusSearch: {
                if horizontalSizeClass == .compact {
                    navigationPath = []
                    compactTab = .search
                } else {
                    detailPath = []
                    withLibraryVisible { externalSearchTrigger.toggle() }
                }
            },
            setLayoutMode: { mode in
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                    layoutModeRaw = mode.rawValue
                }
            },
            currentLayoutMode: currentLayoutMode,
            hasActiveSheet: showingSettings || hasActiveLibrarySheet,
            dismissActiveSheet: {
                if showingSettings {
                    showingSettings = false
                    return true
                }
                if hasActiveLibrarySheet {
                    externalDismissSheetTrigger.toggle()
                    return true
                }
                return false
            },
            openSelectedInNewWindow: openSelectedInNewWindowAction
        ))
        .task {
            performInitialLaunchIfNeeded { paper, autoPlay in
                openPaperInCurrentWindow(paperID: paper.id, autoPlay: autoPlay)
            }
            #if DEBUG && targetEnvironment(simulator)
            if UserDefaults.standard.bool(forKey: "openSettings") { showingSettings = true }
            if UserDefaults.standard.bool(forKey: "openRecentlyDeleted") { sidebarSelection = .recentlyDeleted }
            #endif
        }
    }

    // MARK: - iPhone / Compact Layout

    private enum CompactTab: String, Hashable {
        case papers, books, notes, search
    }

    private static func initialCompactTab() -> CompactTab {
        #if DEBUG && targetEnvironment(simulator)
        if let raw = UserDefaults.standard.string(forKey: "openTab"), let tab = CompactTab(rawValue: raw) {
            return tab
        }
        #endif
        return .papers
    }

    private func compactLibrary(shelf: Shelf) -> some View {
        LibraryView(
            libraryStore: libraryStore,
            engineManager: engineManager,
            playback: playback,
            syncService: syncService,
            navigationPath: $navigationPath,
            compactShelf: shelf,
            externalImportTrigger: $externalImportTrigger,
            externalSearchTrigger: $externalSearchTrigger,
            externalDismissSheetTrigger: $externalDismissSheetTrigger,
            hasActiveSheet: $hasActiveLibrarySheet
        )
    }

    /// Only the visible tab owns the shared path, so a paper opened from any tab pushes exactly one reader.
    private func compactPath(for tab: CompactTab) -> Binding<[PaperNavigationTarget]> {
        Binding(
            get: { compactTab == tab ? navigationPath : [] },
            set: { if compactTab == tab { navigationPath = $0 } }
        )
    }

    @ViewBuilder
    private func compactStack<Content: View>(_ tab: CompactTab, @ViewBuilder content: () -> Content) -> some View {
        NavigationStack(path: compactPath(for: tab)) {
            content()
                .navigationDestination(for: PaperNavigationTarget.self) { target in
                    if let paper = libraryStore.papers.first(where: { $0.id == target.paperID }) {
                        ReaderView(
                            paper: paper,
                            autoStartPlayback: target.autoPlay,
                            initialJumpBlockID: target.initialBlockID,
                            libraryStore: libraryStore,
                            engineManager: engineManager,
                            playback: playback,
                            syncService: syncService
                        )
                        .id(paper.id)
                        .toolbarVisibility(.hidden, for: .tabBar)
                    } else {
                        ContentUnavailableView(
                            "Paper Unavailable",
                            systemImage: "doc.questionmark",
                            description: Text("This paper may have been deleted.")
                        )
                    }
                }
        }
    }

    /// iPhone: Papers, Books and Notes tabs, each with its own stack and title bar.
    private var compactStackShell: some View {
        TabView(selection: $compactTab) {
            Tab("Papers", systemImage: "doc.text", value: CompactTab.papers) {
                compactStack(.papers) { compactLibrary(shelf: .paper) }
            }
            Tab("Books", systemImage: "book.closed", value: CompactTab.books) {
                compactStack(.books) { compactLibrary(shelf: .book) }
            }
            Tab("Notes", systemImage: "note.text", value: CompactTab.notes) {
                compactStack(.notes) {
                    AnnotationsListView(
                        papers: libraryStore.papers,
                        scopedPaper: nil,
                        annotationStore: .shared,
                        onJumpToAnnotation: { paper, annotation in
                            navigationPath = [PaperNavigationTarget(
                                paperID: paper.id,
                                autoPlay: false,
                                initialBlockID: annotation.anchor.start.blockID
                            )]
                        }
                    )
                }
            }
            Tab(value: CompactTab.search, role: .search) {
                compactStack(.search) {
                    LibrarySearchTabView(libraryStore: libraryStore) { paper, hit in
                        navigationPath = [PaperNavigationTarget(
                            paperID: paper.id,
                            autoPlay: false,
                            initialBlockID: hit.blockID
                        )]
                    }
                }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .modifier(MiniPlayerAccessoryModifier(playback: playback, isEnabled: showsMiniPlayerAccessory) {
            guard let paperID = playback.paper?.id else { return }
            if navigationPath.last?.paperID != paperID {
                navigationPath = [PaperNavigationTarget(paperID: paperID, autoPlay: false)]
            }
        })
    }

    private var showsMiniPlayerAccessory: Bool {
        // The reader carries its own playback bar, so the accessory only shows on the library tabs.
        playback.paper != nil && !playback.utterances.isEmpty && navigationPath.isEmpty
    }

    // MARK: - iPad Layout

    /// iPad: sidebar and one wide library column. A paper pushes the reader onto the library's stack
    /// and the sidebar collapses so the reader gets the whole width; going back restores it.
    private var padSplitShell: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            LibrarySidebarView(
                libraryStore: libraryStore,
                selection: $sidebarSelection,
                showingSettings: $showingSettings,
                showingNewCollectionAlert: $showingNewCollectionAlert,
                onRenameCollection: { col in
                    renameTargetCollection = col
                    renameCollectionText = col.name
                }
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
        } detail: {
            NavigationStack(path: $detailPath) {
                padLibraryRoot
                    .navigationDestination(for: DetailRoute.self) { route in
                        padDestination(route)
                    }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: padIsReading) { _, reading in
            if reading {
                readerColumnsWhileReading = readerShowsSidebar
                setColumnVisibility(readerShowsSidebar ? .all : .detailOnly)
            } else {
                if !closingReaderFromSidebar, let shown = readerColumnsWhileReading {
                    readerShowsSidebar = shown
                }
                readerColumnsWhileReading = nil
                closingReaderFromSidebar = false
                setColumnVisibility(.all)
            }
        }
        .onChange(of: columnVisibility) { _, visibility in
            // Remember the user's own choice while a paper is open (not the focus mode's).
            guard padIsReading, !ReaderFullScreen.shared.isActive else { return }
            readerColumnsWhileReading = visibility != .detailOnly
        }
        .onChange(of: sidebarSelection) { _, _ in
            guard !detailPath.isEmpty else { return }
            closingReaderFromSidebar = padIsReading
            detailPath = []
        }
        .onChange(of: detailPath) { _, path in
            selectedPaperID = path.last?.readerTarget?.paperID
        }
        .onChange(of: ReaderFullScreen.shared.isActive) { _, _ in applyFocusColumns() }
    }

    private var padIsReading: Bool {
        detailPath.last?.readerTarget != nil
    }

    private func setColumnVisibility(_ visibility: NavigationSplitViewVisibility) {
        guard columnVisibility != visibility else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) {
            columnVisibility = visibility
        }
    }

    private func pushReader(_ target: PaperNavigationTarget) {
        if let last = detailPath.last, last.readerTarget != nil {
            detailPath[detailPath.count - 1] = .reader(target)
        } else {
            detailPath.append(.reader(target))
        }
    }

    @ViewBuilder
    private var padLibraryRoot: some View {
        Group {
            if sidebarSelection == .highlightsAndNotes {
                AnnotationsListView(
                    papers: libraryStore.papers,
                    scopedPaper: nil,
                    annotationStore: .shared,
                    onJumpToAnnotation: { paper, annotation in
                        pushReader(PaperNavigationTarget(
                            paperID: paper.id,
                            autoPlay: false,
                            initialBlockID: annotation.anchor.start.blockID
                        ))
                    }
                )
            } else if case .topic(let path) = sidebarSelection {
                TopicNodeView(libraryStore: libraryStore, path: path, route: DetailRoute.topic) { paper in
                    pushReader(PaperNavigationTarget(paperID: paper.id, autoPlay: false))
                }
                .id(path)
            } else if sidebarSelection == .recentlyDeleted {
                RecentlyDeletedView(libraryStore: libraryStore)
            } else {
                LibraryView(
                    libraryStore: libraryStore,
                    engineManager: engineManager,
                    playback: playback,
                    syncService: syncService,
                    navigationPath: $navigationPath,
                    libraryFilter: activeLibraryFilter,
                    selectedPaperID: $selectedPaperID,
                    isEmbeddedInSplitView: true,
                    onOpenPaperInSplit: { paper, autoPlay in
                        pushReader(PaperNavigationTarget(paperID: paper.id, autoPlay: autoPlay))
                    },
                    onOpenPaperAtBlockInSplit: { paper, blockID in
                        pushReader(PaperNavigationTarget(paperID: paper.id, autoPlay: false, initialBlockID: blockID))
                    },
                    externalImportTrigger: $externalImportTrigger,
                    externalSearchTrigger: $externalSearchTrigger,
                    externalDismissSheetTrigger: $externalDismissSheetTrigger,
                    hasActiveSheet: $hasActiveLibrarySheet
                )
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if playback.paper != nil && !playback.utterances.isEmpty {
                MiniPlayerBar(playback: playback)
            }
        }
    }

    @ViewBuilder
    private func padDestination(_ route: DetailRoute) -> some View {
        switch route {
        case .topic(let path):
            TopicNodeView(libraryStore: libraryStore, path: path, route: DetailRoute.topic) { paper in
                pushReader(PaperNavigationTarget(paperID: paper.id, autoPlay: false))
            }
        case .reader(let target):
            if let paper = libraryStore.papers.first(where: { $0.id == target.paperID }) {
                ReaderView(
                    paper: paper,
                    autoStartPlayback: target.autoPlay,
                    initialJumpBlockID: target.initialBlockID,
                    libraryStore: libraryStore,
                    engineManager: engineManager,
                    playback: playback,
                    syncService: syncService
                )
                .id("\(paper.id.uuidString)-\(target.initialBlockID ?? "")")
            } else {
                ContentUnavailableView(
                    "Paper Unavailable",
                    systemImage: "doc.questionmark",
                    description: Text("This paper may have been deleted.")
                )
            }
        }
    }

    // MARK: - Mac / Three-Column Split Layout

    private var regularSplitShell: some View {
        NavigationSplitView(
            columnVisibility: $columnVisibility,
            preferredCompactColumn: $preferredCompactColumn
        ) {
            LibrarySidebarView(
                libraryStore: libraryStore,
                selection: $sidebarSelection,
                showingSettings: $showingSettings,
                showingNewCollectionAlert: $showingNewCollectionAlert,
                onRenameCollection: { col in
                    renameTargetCollection = col
                    renameCollectionText = col.name
                }
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 300)
        } content: {
            Group {
                if sidebarSelection == .highlightsAndNotes {
                    AnnotationsListView(
                        papers: libraryStore.papers,
                        scopedPaper: nil,
                        annotationStore: .shared,
                        onJumpToAnnotation: { paper, annotation in
                            autoPlayPaperID = nil
                            initialJumpBlockID = annotation.anchor.start.blockID
                            selectedPaperID = paper.id
                        }
                    )
                } else if case .topic(let path) = sidebarSelection {
                    NavigationStack {
                        TopicsBrowserView(libraryStore: libraryStore, rootPath: path) { paper in
                            initialJumpBlockID = nil
                            autoPlayPaperID = nil
                            selectedPaperID = paper.id
                        }
                    }
                    .id(path)
                } else if sidebarSelection == .recentlyDeleted {
                    RecentlyDeletedView(libraryStore: libraryStore)
                } else {
                    LibraryView(
                        libraryStore: libraryStore,
                        engineManager: engineManager,
                        playback: playback,
                        syncService: syncService,
                        navigationPath: $navigationPath,
                        libraryFilter: activeLibraryFilter,
                        selectedPaperID: $selectedPaperID,
                        isEmbeddedInSplitView: true,
                        onOpenPaperInSplit: { paper, autoPlay in
                            initialJumpBlockID = nil
                            autoPlayPaperID = autoPlay ? paper.id : nil
                            selectedPaperID = paper.id
                        },
                        onOpenPaperAtBlockInSplit: { paper, blockID in
                            autoPlayPaperID = nil
                            initialJumpBlockID = blockID
                            selectedPaperID = paper.id
                        },
                        externalImportTrigger: $externalImportTrigger,
                        externalSearchTrigger: $externalSearchTrigger,
                        externalDismissSheetTrigger: $externalDismissSheetTrigger,
                        hasActiveSheet: $hasActiveLibrarySheet
                    )
                }
            }
            .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 460)
        } detail: {
            Group {
                if let paper = selectedPaper {
                    ReaderView(
                        paper: paper,
                        autoStartPlayback: autoPlayPaperID == paper.id,
                        initialJumpBlockID: initialJumpBlockID,
                        libraryStore: libraryStore,
                        engineManager: engineManager,
                        playback: playback,
                        syncService: syncService,
                        onSidePanelNeedsRoom: foldColumnsForSidePanel
                    )
                    .id("\(paper.id.uuidString)-\(initialJumpBlockID ?? "")")
                } else if sidebarSelection == .highlightsAndNotes {
                    HighlightsNotesDetailView(playback: playback, papers: libraryStore.papers, annotationStore: .shared) {
                        sidebarSelection = .all
                    }
                } else {
                    NoPaperSelectedDetailView(
                        playback: playback,
                        hasAnyPapers: !libraryStore.papers.isEmpty,
                        onImport: { externalImportTrigger.toggle() }
                    )
                }
            }
        }
        .onChange(of: ReaderFullScreen.shared.isActive) { _, _ in applyFocusColumns() }
        .onChange(of: macWindowIsFullScreen) { _, _ in applyFocusColumns() }
        .onChange(of: selectedPaperID) { _, _ in applyFocusColumns() }
        #if targetEnvironment(macCatalyst)
        .onReceive(NotificationCenter.default.publisher(for: .macToggleFocusColumns)) { _ in
            // Fallback when system full screen is unavailable: collapse or restore the columns.
            if columnVisibility == .detailOnly {
                columnVisibility = columnVisibilityBeforeFullScreen ?? .all
                columnVisibilityBeforeFullScreen = nil
            } else {
                columnVisibilityBeforeFullScreen = columnVisibility
                columnVisibility = .detailOnly
            }
        }
        #endif
    }

    /// Focus mode: the reader alone. iPad uses the reader's own full screen; the Mac follows the window's
    /// system full screen, and only while a paper is open. Leaving restores the columns.
    private func applyFocusColumns() {
        #if targetEnvironment(macCatalyst)
        let focus = macWindowIsFullScreen && selectedPaperID != nil
        #else
        let focus = ReaderFullScreen.shared.isActive
        #endif
        if focus {
            if columnVisibilityBeforeFullScreen == nil { columnVisibilityBeforeFullScreen = columnVisibility }
            columnVisibility = .detailOnly
        } else if let saved = columnVisibilityBeforeFullScreen {
            columnVisibility = saved
            columnVisibilityBeforeFullScreen = nil
        }
    }

    /// Mac: a narrow window can't hold the library columns, the paper and its side panel together.
    private func foldColumnsForSidePanel(_ needsRoom: Bool) {
        if needsRoom {
            columnVisibilityBeforeSidePanel = columnVisibility
            setColumnVisibility(.detailOnly)
        } else if let saved = columnVisibilityBeforeSidePanel {
            columnVisibilityBeforeSidePanel = nil
            // Already changed by the reader or by full screen: leave it.
            if columnVisibility == .detailOnly, columnVisibilityBeforeFullScreen == nil { setColumnVisibility(saved) }
        }
    }

    // MARK: - Helpers

    /// The file importer and the search field belong to `LibraryView`, which isn't on screen while Notes,
    /// a topic or Recently Deleted is showing. Switches to All Items first, then runs `action`.
    private func withLibraryVisible(_ action: @escaping @MainActor () -> Void) {
        guard horizontalSizeClass != .compact, let sidebarSelection, sidebarSelection.libraryFilter == nil else {
            action()
            return
        }
        self.sidebarSelection = .all
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            action()
        }
    }

    private var openSelectedInNewWindowAction: (() -> Void)? {
        guard supportsMultipleWindows, let paperID = selectedPaper?.id else { return nil }
        return {
            openWindow(id: "paper-reader", value: paperID)
        }
    }

    private func openPaperInCurrentWindow(paperID: UUID, autoPlay: Bool) {
        #if targetEnvironment(macCatalyst)
        // On iPad the reader is pushed over whatever list is showing, Notes included, so going
        // back returns there; the Mac's detail column has no room for Notes and a paper at once.
        if sidebarSelection == .highlightsAndNotes {
            sidebarSelection = .all
        }
        #endif
        autoPlayPaperID = autoPlay ? paperID : nil
        selectedPaperID = paperID
        if horizontalSizeClass == .compact {
            navigationPath = [PaperNavigationTarget(paperID: paperID, autoPlay: autoPlay)]
        } else {
            #if !targetEnvironment(macCatalyst)
            detailPath = [.reader(PaperNavigationTarget(paperID: paperID, autoPlay: autoPlay))]
            #endif
        }
    }

    private func syncNavigationForSizeClassChange(from oldSize: UserInterfaceSizeClass?, to newSize: UserInterfaceSizeClass?) {
        guard oldSize != newSize else { return }
        if oldSize == .regular && newSize == .compact {
            #if !targetEnvironment(macCatalyst)
            if let target = detailPath.last?.readerTarget {
                navigationPath = [target]
                detailPath = []
                return
            }
            #endif
            if sidebarSelection != .highlightsAndNotes,
               let paperID = selectedPaperID,
               navigationPath.last?.paperID != paperID {
                navigationPath = [PaperNavigationTarget(paperID: paperID, autoPlay: false)]
            }
        } else if oldSize == .compact && newSize == .regular {
            if let top = navigationPath.last {
                selectedPaperID = top.paperID
                autoPlayPaperID = nil
                #if !targetEnvironment(macCatalyst)
                detailPath = [.reader(PaperNavigationTarget(paperID: top.paperID, autoPlay: false, initialBlockID: top.initialBlockID))]
                #endif
            }
        }
    }
}

/// What the iPad library stack can push: a subtopic, or the reader.
enum DetailRoute: Hashable {
    case topic([String])
    case reader(PaperNavigationTarget)

    var readerTarget: PaperNavigationTarget? {
        if case .reader(let target) = self { return target }
        return nil
    }
}

private struct NoPaperSelectedDetailView: View {
    @Bindable var playback: PlaybackController
    let hasAnyPapers: Bool
    let onImport: () -> Void

    private var showMiniPlayer: Bool {
        playback.paper != nil && !playback.utterances.isEmpty
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ContentUnavailableView {
                Label("Select a Paper", systemImage: "book.pages")
            } description: {
                if hasAnyPapers {
                    Text("Choose a paper or book from your library to read and listen.")
                } else {
                    Text("Import a PDF, EPUB, or .papervoice file to get started.")
                }
            } actions: {
                if !hasAnyPapers {
                    Button("Import Documents…", action: onImport)
                        .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground))

            if showMiniPlayer {
                MiniPlayerBar(playback: playback)
            }
        }
    }
}

/// Bottom accessory for the iPhone tab bar. `isEnabled:` needs iOS 26.1; on 26.0 the accessory is
/// always attached and shows only while something is loaded.
private struct MiniPlayerAccessoryModifier: ViewModifier {
    let playback: PlaybackController
    let isEnabled: Bool
    let onOpen: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isEnabled) {
                MiniPlayerAccessoryView(playback: playback, onOpen: onOpen)
            }
        } else {
            content.tabViewBottomAccessory {
                MiniPlayerAccessoryView(playback: playback, onOpen: onOpen)
            }
        }
    }
}

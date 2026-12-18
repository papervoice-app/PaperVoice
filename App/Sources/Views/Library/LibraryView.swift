import Annotations
import PaperModel
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Bindable var libraryStore: LibraryStore
    @Bindable var engineManager: SpeechEngineManager
    @Bindable var playback: PlaybackController
    @Bindable var syncService: SyncService

    @Binding var navigationPath: [PaperNavigationTarget]
    var libraryFilter: LibraryFilter = .all
    var selectedPaperID: Binding<UUID?>? = nil
    var isEmbeddedInSplitView: Bool = false
    /// iPhone tabs: show only this shelf (Papers or Books), with its own Continue shelf.
    var compactShelf: Shelf? = nil
    var onOpenPaperInSplit: ((Paper, Bool) -> Void)? = nil
    var onOpenPaperAtBlockInSplit: ((Paper, String?) -> Void)? = nil
    @Binding var externalImportTrigger: Bool
    @Binding var externalSearchTrigger: Bool
    @Binding var externalDismissSheetTrigger: Bool
    @Binding var hasActiveSheet: Bool

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows

    @AppStorage("libraryLayoutMode") private var layoutModeRaw: String = LibraryLayoutMode.grid.rawValue

    @State private var coverService = CoverService()
    @State private var searchQuery = ""
    @State private var isSearchPresented = false
    @State private var sortOrder: LibrarySortOrder = .recentlyOpened
    @State private var selectedCollectionID: UUID?

    @State private var showingFileImporter = false
    @State private var showingAddFromLink = false
    @State private var addFromLinkText = ""
    @State private var similarFor: Paper?
    @State private var topicTarget: Paper?
    @State private var showingTopics = false
    private let linkImportService = LinkImportService.shared
    @State private var showingSettings = false
    @State private var showingNewCollectionAlert = false
    @State private var newCollectionName = ""
    @State private var detailTargetPaper: Paper?
    @State private var collectionTargetPaper: Paper?
    @State private var paperPendingDeletion: Paper?
    @State private var renameTargetCollection: PaperCollection?
    @State private var renameCollectionText = ""
    @State private var importPickerError: String?
    @State private var isFileDropTargeted = false
    @State private var annotationStore = AnnotationStore.shared
    @State private var showingAllHighlights = false

    init(
        libraryStore: LibraryStore,
        engineManager: SpeechEngineManager,
        playback: PlaybackController,
        syncService: SyncService,
        navigationPath: Binding<[PaperNavigationTarget]>,
        libraryFilter: LibraryFilter = .all,
        selectedPaperID: Binding<UUID?>? = nil,
        isEmbeddedInSplitView: Bool = false,
        compactShelf: Shelf? = nil,
        onOpenPaperInSplit: ((Paper, Bool) -> Void)? = nil,
        onOpenPaperAtBlockInSplit: ((Paper, String?) -> Void)? = nil,
        externalImportTrigger: Binding<Bool> = .constant(false),
        externalSearchTrigger: Binding<Bool> = .constant(false),
        externalDismissSheetTrigger: Binding<Bool> = .constant(false),
        hasActiveSheet: Binding<Bool> = .constant(false)
    ) {
        self.libraryStore = libraryStore
        self.engineManager = engineManager
        self.playback = playback
        self.syncService = syncService
        self._navigationPath = navigationPath
        self.libraryFilter = libraryFilter
        self.selectedPaperID = selectedPaperID
        self.isEmbeddedInSplitView = isEmbeddedInSplitView
        self.compactShelf = compactShelf
        self.onOpenPaperInSplit = onOpenPaperInSplit
        self.onOpenPaperAtBlockInSplit = onOpenPaperAtBlockInSplit
        self._externalImportTrigger = externalImportTrigger
        self._externalSearchTrigger = externalSearchTrigger
        self._externalDismissSheetTrigger = externalDismissSheetTrigger
        self._hasActiveSheet = hasActiveSheet
    }

    private var layoutMode: LibraryLayoutMode {
        LibraryLayoutMode(rawValue: layoutModeRaw) ?? .grid
    }

    private var activeCollectionID: UUID? {
        isEmbeddedInSplitView ? libraryFilter.collectionID : selectedCollectionID
    }

    private var displayedPapers: [Paper] {
        var base = libraryStore.filteredPapers(
            query: searchQuery,
            collectionID: activeCollectionID,
            sortOrder: sortOrder
        )
        if let compactShelf, !isEmbeddedInSplitView {
            base = base.filter { $0.shelf == compactShelf }
        }
        guard isEmbeddedInSplitView else { return base }

        switch libraryFilter {
        case .continueReading:
            return base.filter { paper in
                guard libraryStore.progress(for: paper.id) != nil else { return false }
                return effectiveProgressFraction(for: paper) < 0.98
            }
        case .all, .collection:
            return base
        case .papers:
            return base.filter { $0.shelf == .paper }
        case .books:
            return base.filter { $0.shelf == .book }
        case .finished:
            return base.filter { effectiveProgressFraction(for: $0) >= 0.98 }
        }
    }

    private var continueItems: [ContinueShelfItem] {
        guard searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              activeCollectionID == nil,
              (!isEmbeddedInSplitView || libraryFilter.showsContinueShelf) else {
            return []
        }

        let shelfPapers = libraryStore.papers.filter { paper in
            guard let compactShelf, !isEmbeddedInSplitView else { return true }
            return paper.shelf == compactShelf
        }
        let inProgress: [ContinueShelfItem] = shelfPapers.compactMap { paper in
            guard let progress = libraryStore.progress(for: paper.id) else { return nil }
            // Finished papers leave the Continue shelf, as in Apple Books.
            guard libraryStore.progressFraction(for: paper) < 0.98 else { return nil }
            let lastOpened = max(progress.updatedAt, libraryStore.lastOpenedDate(for: paper))
            return ContinueShelfItem(
                id: paper.id,
                paper: paper,
                progressFraction: libraryStore.progressFraction(for: paper),
                lastOpened: lastOpened
            )
        }
        .sorted { $0.lastOpened > $1.lastOpened }

        if !inProgress.isEmpty {
            return Array(inProgress.prefix(8))
        }

        if let fallback = libraryStore.continueListeningPaper,
           compactShelf == nil || isEmbeddedInSplitView || fallback.shelf == compactShelf,
           libraryStore.progressFraction(for: fallback) < 0.98 {
            return [
                ContinueShelfItem(
                    id: fallback.id,
                    paper: fallback,
                    progressFraction: libraryStore.progressFraction(for: fallback),
                    lastOpened: libraryStore.lastOpenedDate(for: fallback)
                )
            ]
        }

        return []
    }

    private var navigationTitleText: String {
        guard isEmbeddedInSplitView else {
            switch compactShelf {
            case .paper: return "Papers"
            case .book: return "Books"
            case nil: return "Library"
            }
        }
        switch libraryFilter {
        case .continueReading: return "Continue"
        case .all: return "All Papers"
        case .papers: return "Papers"
        case .books: return "Books"
        case .finished: return "Finished"
        case .collection(let id):
            return libraryStore.collections.first(where: { $0.id == id })?.name ?? "Collection"
        }
    }

    private var sectionHeaderTitle: String {
        if isEmbeddedInSplitView {
            switch libraryFilter {
            case .continueReading: return "In Progress"
            case .all: return "All Papers"
            case .papers: return "Papers"
            case .books: return "Books"
            case .finished: return "Finished"
            case .collection: return navigationTitleText
            }
        }
        if let compactShelf { return selectedCollectionName ?? (compactShelf == .book ? "All Books" : "All Papers") }
        return selectedCollectionName ?? "All Papers"
    }

    @ToolbarContentBuilder
    private var libraryToolbar: some ToolbarContent {
        #if targetEnvironment(macCatalyst)
        // One standard toolbar group on the Mac: sort, layout, and a single Add menu.
        ToolbarItemGroup(placement: .primaryAction) {
            if syncService.isSyncing {
                ProgressView()
                    .controlSize(.small)
            }

            Menu {
                Picker("Sort", selection: $sortOrder) {
                    ForEach(LibrarySortOrder.allCases) { order in
                        Text(order.displayName).tag(order)
                    }
                }
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }
            .help("Sort")

            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                    layoutModeRaw = (layoutMode == .grid ? LibraryLayoutMode.list : .grid).rawValue
                }
            } label: {
                Label(
                    layoutMode == .grid ? "List View" : "Grid View",
                    systemImage: layoutMode == .grid ? LibraryLayoutMode.list.systemImage : LibraryLayoutMode.grid.systemImage
                )
            }
            .help(layoutMode == .grid ? "Switch to list view" : "Switch to grid view")

            Menu {
                Button {
                    showingFileImporter = true
                } label: {
                    Label("Import Documents…", systemImage: "doc.badge.plus")
                }
                Button {
                    addFromLinkText = ""
                    showingAddFromLink = true
                } label: {
                    Label("Add from Link…", systemImage: "link")
                }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .help("Add")
        }
        #else
        ToolbarItemGroup(placement: .topBarLeading) {
            Menu {
                Picker("Sort", selection: $sortOrder) {
                    ForEach(LibrarySortOrder.allCases) { order in
                        Text(order.displayName).tag(order)
                    }
                }
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }

            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                    layoutModeRaw = (layoutMode == .grid ? LibraryLayoutMode.list : .grid).rawValue
                }
            } label: {
                Label(
                    layoutMode == .grid ? "List View" : "Grid View",
                    systemImage: layoutMode == .grid ? LibraryLayoutMode.list.systemImage : LibraryLayoutMode.grid.systemImage
                )
            }
            .accessibilityLabel(layoutMode == .grid ? "Switch to list view" : "Switch to grid view")
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            if syncService.isSyncing {
                ProgressView()
                    .controlSize(.small)
            }

            Menu {
                Button {
                    showingFileImporter = true
                } label: {
                    Label("Import Files…", systemImage: "doc.badge.plus")
                }
                Button {
                    addFromLinkText = ""
                    showingAddFromLink = true
                } label: {
                    Label("Add from Link…", systemImage: "link")
                }
            } label: {
                Label("Import", systemImage: "plus")
            } primaryAction: {
                showingFileImporter = true
            }

            if !isEmbeddedInSplitView {
                Button {
                    showingTopics = true
                } label: {
                    Label("Topics", systemImage: "square.stack.3d.up")
                }

                Button {
                    showingAllHighlights = true
                } label: {
                    Label("Highlights & Notes", systemImage: "highlighter")
                }

                Button {
                    showingSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
        #endif
    }

    private var anySheetPresented: Bool {
        showingSettings || showingAllHighlights || detailTargetPaper != nil || collectionTargetPaper != nil
    }

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var papersByID: [UUID: Paper] {
        Dictionary(uniqueKeysWithValues: libraryStore.papers.map { ($0.id, $0) })
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                if !trimmedSearchQuery.isEmpty {
                    LibrarySearchResultsView(
                        query: trimmedSearchQuery,
                        hits: annotationStore.librarySearchHits,
                        isSearching: annotationStore.isSearchingLibrary,
                        papersByID: papersByID,
                        onSelectHit: { paper, hit in
                            openPaper(paper, autoPlay: false, initialBlockID: hit.blockID)
                        }
                    )
                } else if layoutMode == .grid {
                    gridBody
                } else {
                    listBody
                        .macListLayout()
                }
            }
            .refreshable {
                await syncService.syncIfConfigured(libraryStore: libraryStore)
            }

            if !isEmbeddedInSplitView {
                TopicProgressPill(service: libraryStore.topicService)
            }
        }
        .overlay {
            if isFileDropTargeted {
                dropOverlayView
            }
        }
        .onDrop(of: PaperDropHandler.acceptedFileTypes, isTargeted: $isFileDropTargeted) { providers in
            PaperDropHandler.handleFileDrop(providers: providers, libraryStore: libraryStore)
        }
        .navigationTitle(navigationTitleText)
        .searchable(
            text: $searchQuery,
            isPresented: $isSearchPresented,
            prompt: "Search title, author, or text"
        )
        .toolbar { libraryToolbar }
        .task(id: libraryStore.papers.map(\.id)) {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await annotationStore.syncLibrarySearchIndex(papers: libraryStore.papers)
        }
        .task(id: trimmedSearchQuery) {
            guard !trimmedSearchQuery.isEmpty else {
                _ = await annotationStore.searchLibrary(query: "", papers: libraryStore.papers)
                return
            }
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            _ = await annotationStore.searchLibrary(query: trimmedSearchQuery, papers: libraryStore.papers)
        }
        .sheet(isPresented: $showingTopics) {
            NavigationStack {
                TopicsBrowserView(libraryStore: libraryStore) { paper in
                    showingTopics = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        openPaper(paper, autoPlay: false)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { showingTopics = false }
                    }
                }
            }
            .macSheetFrame(minWidth: 600, minHeight: 560, idealWidth: 680, idealHeight: 680)
        }
        .sheet(item: $topicTarget) { paper in
            TopicEditorSheet(libraryStore: libraryStore, paper: paper)
                .macSheetFrame(minWidth: 480, minHeight: 440, idealWidth: 520, idealHeight: 520)
        }
        .sheet(isPresented: $showingAllHighlights) {
            NavigationStack {
                AnnotationsListView(
                    papers: libraryStore.papers,
                    scopedPaper: nil,
                    annotationStore: annotationStore,
                    onJumpToAnnotation: { paper, annotation in
                        showingAllHighlights = false
                        openPaper(paper, autoPlay: false, initialBlockID: annotation.anchor.start.blockID)
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { showingAllHighlights = false }
                    }
                }
            }
            .macSheetFrame(minWidth: 600, minHeight: 540, idealWidth: 680, idealHeight: 680)
        }
        .onChange(of: externalImportTrigger) { _, _ in
            showingFileImporter = true
        }
        .onChange(of: linkImportService.pendingLinkText, initial: true) { _, text in
            guard let text else { return }
            linkImportService.pendingLinkText = nil
            addFromLinkText = text
            showingAddFromLink = true
        }
        .sheet(isPresented: $showingAddFromLink) {
            AddFromLinkSheet(
                libraryStore: libraryStore,
                service: linkImportService,
                onChooseFromFiles: { showingFileImporter = true },
                initialText: addFromLinkText
            )
        }
        .sheet(item: $similarFor) { paper in
            SimilarPapersView(paper: paper, libraryStore: libraryStore, linkService: linkImportService)
        }
        .onChange(of: externalSearchTrigger) { _, _ in
            isSearchPresented = true
        }
        .onChange(of: externalDismissSheetTrigger) { _, _ in
            showingSettings = false
            showingAllHighlights = false
            detailTargetPaper = nil
            collectionTargetPaper = nil
        }
        .onChange(of: anySheetPresented) { _, newValue in
            hasActiveSheet = newValue
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.pdf, .papervoicePaper, .epubBook],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                libraryStore.enqueueImports(urls: urls)
            case .failure(let error):
                importPickerError = error.localizedDescription
            }
        }
        .sheet(isPresented: $showingSettings) {
            NavigationStack {
                SettingsView(
                    engineManager: engineManager,
                    playback: playback,
                    libraryStore: libraryStore,
                    syncService: syncService
                )
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { showingSettings = false }
                    }
                }
            }
            .onKeyPress(.escape) {
                showingSettings = false
                return .handled
            }
        }
        .sheet(item: $detailTargetPaper) { paper in
            PaperDetailSheet(
                paper: paper,
                libraryStore: libraryStore,
                coverService: coverService,
                playback: playback,
                onRead: {
                    openPaper(paper, autoPlay: false)
                },
                onListen: {
                    resumeOrOpenSpeech(for: paper)
                },
                onManageCollections: {
                    detailTargetPaper = nil
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        collectionTargetPaper = paper
                    }
                },
                onOpenInNewWindow: supportsMultipleWindows ? {
                    openWindow(id: "paper-reader", value: paper.id)
                } : nil,
                onDelete: {
                    // The details sheet dismisses itself first; wait so the dialog isn't swallowed.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(400))
                        requestDelete(paper)
                    }
                }
            )
        }
        .confirmationDialog(
            deleteDialogTitle,
            isPresented: deleteDialogBinding,
            titleVisibility: .visible,
            presenting: paperPendingDeletion
        ) { paper in
            Button("Delete", role: .destructive) {
                deletePaper(paper)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its highlights and notes are deleted too. This can't be undone.")
        }
        .sheet(item: $collectionTargetPaper) { paper in
            PaperCollectionsSheet(paper: paper, libraryStore: libraryStore)
        }
        .alert("New Collection", isPresented: $showingNewCollectionAlert) {
            TextField("e.g. Security, Transformers", text: $newCollectionName)
            Button("Create") {
                libraryStore.createCollection(name: newCollectionName)
                newCollectionName = ""
            }
            Button("Cancel", role: .cancel) {
                newCollectionName = ""
            }
        }
        .alert("Rename Collection", isPresented: renameAlertBinding) {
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
        .alert("Error", isPresented: errorAlertBinding) {
            Button("OK", role: .cancel) {
                libraryStore.lastError = nil
                importPickerError = nil
            }
        } message: {
            Text(libraryStore.lastError ?? importPickerError ?? "")
        }
    }

    // MARK: - Grid Layout

    private var gridColumns: [GridItem] {
        #if targetEnvironment(macCatalyst)
        if !dynamicTypeSize.isAccessibilitySize {
            return [GridItem(.adaptive(minimum: 168, maximum: 216), spacing: 24, alignment: .top)]
        }
        #endif
        if dynamicTypeSize.isAccessibilitySize {
            return [GridItem(.adaptive(minimum: 220, maximum: 320), spacing: 20, alignment: .top)]
        } else if horizontalSizeClass == .regular {
            let minWidth: CGFloat = isEmbeddedInSplitView ? 156 : 185
            let maxWidth: CGFloat = isEmbeddedInSplitView ? 210 : 235
            return [GridItem(.adaptive(minimum: minWidth, maximum: maxWidth), spacing: 20, alignment: .top)]
        } else {
            return [GridItem(.adaptive(minimum: 148, maximum: 205), spacing: 16, alignment: .top)]
        }
    }

    private var horizontalSectionPadding: CGFloat {
        #if targetEnvironment(macCatalyst)
        return 24
        #else
        return horizontalSizeClassPadding
        #endif
    }

    private var horizontalSizeClassPadding: CGFloat {
        if isEmbeddedInSplitView { return 16 }
        return horizontalSizeClass == .regular ? 24 : 16
    }

    private static var gridRowSpacing: CGFloat {
        #if targetEnvironment(macCatalyst)
        28
        #else
        24
        #endif
    }

    private static var importCardInset: CGFloat {
        #if targetEnvironment(macCatalyst)
        18
        #else
        14
        #endif
    }

    private var gridBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !libraryStore.importQueue.isEmpty {
                    ImportQueueSectionView(libraryStore: libraryStore)
                        .padding(Self.importCardInset)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(.secondarySystemGroupedBackground))
                        )
                        .macReadableWidth(720)
                        .padding(.horizontal, horizontalSectionPadding)
                }

                if !isEmbeddedInSplitView && (!libraryStore.collections.isEmpty || !libraryStore.papers.isEmpty) {
                    collectionChipsBar(horizontalPadding: horizontalSectionPadding)
                }

                if !continueItems.isEmpty {
                    ContinueShelfView(
                        items: continueItems,
                        coverService: coverService,
                        libraryStore: libraryStore,
                        activePlaybackPaperID: playback.paper?.id,
                        isPlaybackActive: playback.isPlaying,
                        livePlaybackFraction: playback.utterances.isEmpty ? nil : playback.progressFraction,
                        horizontalPadding: horizontalSectionPadding,
                        maxCardWidth: isEmbeddedInSplitView ? 304 : nil,
                        onOpen: { paper in
                            openPaper(paper, autoPlay: false)
                        },
                        onResume: { paper in
                            resumeOrOpenSpeech(for: paper)
                        },
                        contextMenu: { paper in
                            paperContextMenu(for: paper)
                        }
                    )
                }

                VStack(alignment: .leading, spacing: 14) {
                    if !displayedPapers.isEmpty {
                        HStack(alignment: .firstTextBaseline) {
                            Text(sectionHeaderTitle)
                                .font(.title3.weight(.bold))
                                .accessibilityAddTraits(.isHeader)

                            Text("\(displayedPapers.count)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)

                            Spacer()
                        }
                        .padding(.horizontal, horizontalSectionPadding)
                    }

                    if displayedPapers.isEmpty {
                        // While an import runs, its progress card is the only thing shown.
                        if libraryStore.importQueue.isEmpty {
                            emptyStateView
                                .frame(maxWidth: .infinity)
                                .padding(.top, 36)
                                .padding(.horizontal, horizontalSectionPadding)
                        }
                    } else {
                        LazyVGrid(columns: gridColumns, spacing: horizontalSizeClass == .regular ? Self.gridRowSpacing : 20) {
                            ForEach(displayedPapers) { paper in
                                let entry = coverService.entry(for: paper.id)
                                let fraction = effectiveProgressFraction(for: paper)
                                let isPlaying = playback.paper?.id == paper.id && playback.isPlaying
                                let isSelected = isEmbeddedInSplitView && selectedPaperID?.wrappedValue == paper.id

                                Button {
                                    openPaper(paper, autoPlay: false)
                                } label: {
                                    PaperGridCardView(
                                        paper: paper,
                                        entry: entry,
                                        progressFraction: fraction,
                                        isPlaying: isPlaying,
                                        isSelected: isSelected
                                    )
                                }
                                .buttonStyle(.plain)
                                .macOpenInWindowOnDoubleClick(paper.id)
                                .onDrag {
                                    PaperDragConstants.makeItemProvider(for: paper)
                                }
                                .contextMenu {
                                    paperContextMenu(for: paper)
                                } preview: {
                                    PaperContextPreview(
                                        paper: paper,
                                        entry: entry,
                                        progressFraction: fraction
                                    )
                                }
                                .accessibilityAction(named: "Details") {
                                    detailTargetPaper = paper
                                }
                                .accessibilityAction(named: "Collections") {
                                    collectionTargetPaper = paper
                                }
                                .accessibilityAction(named: "Delete") {
                                    requestDelete(paper)
                                }
                                .task(id: coverTaskID(for: paper)) {
                                    await coverService.ensureLoaded(
                                        for: paper,
                                        paperDirectory: libraryStore.paperDirectory(for: paper.id)
                                    )
                                }
                            }
                        }
                        .padding(.horizontal, horizontalSectionPadding)
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
    }

    // MARK: - List Layout

    private var listBody: some View {
        List {
            if !libraryStore.importQueue.isEmpty {
                Section {
                    ImportQueueSectionView(libraryStore: libraryStore)
                }
            }

            if !isEmbeddedInSplitView && (!libraryStore.collections.isEmpty || !libraryStore.papers.isEmpty) {
                Section {
                    collectionChipsBar(horizontalPadding: 0)
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            if !continueItems.isEmpty {
                Section {
                    ContinueShelfView(
                        items: continueItems,
                        coverService: coverService,
                        libraryStore: libraryStore,
                        activePlaybackPaperID: playback.paper?.id,
                        isPlaybackActive: playback.isPlaying,
                        livePlaybackFraction: playback.utterances.isEmpty ? nil : playback.progressFraction,
                        horizontalPadding: 0,
                        maxCardWidth: isEmbeddedInSplitView ? 292 : nil,
                        onOpen: { paper in
                            openPaper(paper, autoPlay: false)
                        },
                        onResume: { paper in
                            resumeOrOpenSpeech(for: paper)
                        },
                        contextMenu: { paper in
                            paperContextMenu(for: paper)
                        }
                    )
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }

            if displayedPapers.isEmpty {
                if libraryStore.importQueue.isEmpty {
                    Section {
                        emptyStateView
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }
            } else {
                Section("\(sectionHeaderTitle) (\(displayedPapers.count))") {
                    ForEach(displayedPapers) { paper in
                        paperListRow(paper)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: - Helpers & Subviews

    /// One row of the paper list. Kept out of `body` so the type checker handles it on its own.
    @ViewBuilder
    private func paperListRow(_ paper: Paper) -> some View {
        let entry = coverService.entry(for: paper.id)
        let fraction = effectiveProgressFraction(for: paper)
        let isPlaying = playback.paper?.id == paper.id && playback.isPlaying
        let isSelected = isEmbeddedInSplitView && selectedPaperID?.wrappedValue == paper.id

        Button {
            openPaper(paper, autoPlay: false)
        } label: {
            PaperRowView(
                paper: paper,
                entry: entry,
                progressFraction: fraction,
                lastOpened: libraryStore.lastOpenedDate(for: paper),
                collections: libraryStore.collections(for: paper.id),
                isPlaying: isPlaying
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .macOpenInWindowOnDoubleClick(paper.id)
        .hoverEffect(.highlight)
        .listRowBackground(
            isSelected ? Color.accentColor.opacity(0.14) : nil
        )
        .onDrag {
            PaperDragConstants.makeItemProvider(for: paper)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                requestDelete(paper)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .contextMenu {
            paperContextMenu(for: paper)
        } preview: {
            PaperContextPreview(
                paper: paper,
                entry: entry,
                progressFraction: fraction
            )
        }
        .accessibilityAction(named: "Details") {
            detailTargetPaper = paper
        }
        .accessibilityAction(named: "Collections") {
            collectionTargetPaper = paper
        }
        .accessibilityAction(named: "Delete") {
            requestDelete(paper)
        }
        .task(id: coverTaskID(for: paper)) {
            await coverService.ensureLoaded(
                for: paper,
                paperDirectory: libraryStore.paperDirectory(for: paper.id)
            )
        }
    }

    private var dropOverlayView: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                )

            VStack(spacing: 12) {
                Image(systemName: "square.and.arrow.down.on.square")
                    .font(.largeTitle)
                    .foregroundStyle(Color.accentColor)
                Text("Drop to Import")
                    .font(.headline)
                Text("PDF, EPUB, or .papervoice documents")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
        }
        .padding(16)
        .allowsHitTesting(false)
    }

    private var selectedCollectionName: String? {
        guard let selectedCollectionID else { return nil }
        return libraryStore.collections.first(where: { $0.id == selectedCollectionID })?.name
    }

    private func coverTaskID(for paper: Paper) -> String {
        "\(paper.id.uuidString)-\(paper.blocks.count)-\(paper.coverImagePath ?? "")"
    }

    private func effectiveProgressFraction(for paper: Paper) -> Double {
        if playback.paper?.id == paper.id && !playback.utterances.isEmpty {
            return playback.progressFraction
        }
        return libraryStore.progressFraction(for: paper)
    }

    private func openPaper(_ paper: Paper, autoPlay: Bool, initialBlockID: String? = nil) {
        if let initialBlockID, isEmbeddedInSplitView, let onOpenPaperAtBlockInSplit {
            onOpenPaperAtBlockInSplit(paper, initialBlockID)
        } else if isEmbeddedInSplitView, let onOpenPaperInSplit {
            onOpenPaperInSplit(paper, autoPlay)
        } else if isEmbeddedInSplitView, let selectedPaperID {
            selectedPaperID.wrappedValue = paper.id
        } else {
            navigationPath.append(PaperNavigationTarget(paperID: paper.id, autoPlay: autoPlay, initialBlockID: initialBlockID))
        }
    }

    private func resumeOrOpenSpeech(for paper: Paper) {
        if playback.paper?.id == paper.id && !playback.utterances.isEmpty {
            playback.togglePlayPause()
        } else {
            openPaper(paper, autoPlay: true)
        }
    }

    private func collectionChipsBar(horizontalPadding: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                collectionChip(title: "All", isSelected: selectedCollectionID == nil) {
                    selectedCollectionID = nil
                }

                ForEach(libraryStore.collections) { col in
                    collectionChip(
                        title: "\(col.name) (\(col.paperIDs.count))",
                        isSelected: selectedCollectionID == col.id
                    ) {
                        selectedCollectionID = (selectedCollectionID == col.id) ? nil : col.id
                    }
                    .contextMenu {
                        Button("Rename", systemImage: "pencil") {
                            renameTargetCollection = col
                            renameCollectionText = col.name
                        }
                        Button("Delete Collection", systemImage: "trash", role: .destructive) {
                            if selectedCollectionID == col.id {
                                selectedCollectionID = nil
                            }
                            libraryStore.deleteCollection(col.id)
                        }
                    }
                }

                Button {
                    showingNewCollectionAlert = true
                } label: {
                    Label("New Tag", systemImage: "plus")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
            }
            .padding(.horizontal, horizontalPadding)
        }
    }

    private func collectionChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(isSelected ? Color.accentColor : Color(.secondarySystemFill))
                )
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    @ViewBuilder
    private func paperContextMenu(for paper: Paper) -> some View {
        if supportsMultipleWindows {
            Button("Open in New Window", systemImage: "macwindow.badge.plus") {
                openWindow(id: "paper-reader", value: paper.id)
            }
        }

        Button("Details…", systemImage: "info.circle") {
            detailTargetPaper = paper
        }

        Button("Collections…", systemImage: "tag") {
            collectionTargetPaper = paper
        }

        Button("Edit Topics…", systemImage: "square.stack.3d.up") {
            topicTarget = paper
        }

        Button("Similar Papers", systemImage: "sparkles.rectangle.stack") {
            similarFor = paper
        }

        if paper.shelf == .book {
            Button("Move to Papers", systemImage: "doc.text") {
                libraryStore.setShelf(.paper, for: paper)
            }
        } else {
            Button("Move to Books", systemImage: "book.closed") {
                libraryStore.setShelf(.book, for: paper)
            }
        }

        ShareLink(
            item: PaperPackageTransferable(
                paper: paper,
                paperDirectory: libraryStore.paperDirectory(for: paper.id)
            ),
            preview: SharePreview(paper.title, icon: Image(systemName: "doc.richtext"))
        ) {
            Label("Share .papervoice", systemImage: "square.and.arrow.up")
        }

        if FileManager.default.fileExists(atPath: libraryStore.originalPDFURL(for: paper.id).path) {
            let altSource: ImportSource = (paper.source == .arxivHTML) ? .pdfOnDevice : .arxivHTML
            let altLabel = (altSource == .arxivHTML)
                ? "Re-import via arXiv HTML"
                : "Re-import via On-Device PDF"
            Button(altLabel, systemImage: "arrow.triangle.2.circlepath") {
                Task { await libraryStore.reimport(paper: paper, using: altSource) }
            }
            .disabled(libraryStore.isImporting)
        }

        Divider()

        Button("Delete…", systemImage: "trash", role: .destructive) {
            requestDelete(paper)
        }
    }

    /// The shelf this view shows (iPhone tab or iPad sidebar item), if any.
    private var visibleShelf: Shelf? {
        if let compactShelf, !isEmbeddedInSplitView { return compactShelf }
        switch libraryFilter {
        case .papers: return .paper
        case .books: return .book
        default: return nil
        }
    }

    private var emptyStateView: some View {
        let searching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let noun = visibleShelf == .book ? "Books" : (visibleShelf == .paper ? "Papers" : "Items")
        return ContentUnavailableView {
            if searching {
                Label("No Results for \u{201C}\(searchQuery)\u{201D}", systemImage: "magnifyingglass")
            } else if activeCollectionID != nil {
                Label("No \(noun) in This Collection", systemImage: "rectangle.stack")
            } else if libraryFilter == .finished {
                Label("Nothing Finished Yet", systemImage: "checkmark.circle")
            } else if libraryFilter == .continueReading {
                Label("Nothing in Progress", systemImage: "book")
            } else {
                Label("No \(noun) Yet", systemImage: visibleShelf == .book ? "books.vertical" : "doc.text")
            }
        } description: {
            if searching {
                Text("Check the spelling or try a different search.")
            } else if activeCollectionID != nil {
                Text("Add items to this collection from their context menu.")
            } else if libraryFilter == .finished {
                Text("Papers and books you finish appear here.")
            } else if libraryFilter == .continueReading {
                Text("Papers and books you start reading appear here.")
            } else if visibleShelf == .book {
                Text("Import EPUB books or PDF books from Files. Long PDFs without an abstract are shelved here automatically.")
            } else {
                Text("Import PDFs or arXiv papers from Files, or share a document into PaperVoice.")
            }
        } actions: {
            if !searching && activeCollectionID == nil && libraryFilter != .finished && libraryFilter != .continueReading {
                Button("Import Documents") {
                    showingFileImporter = true
                }
                .buttonStyle(.borderedProminent)
                Button("Add from Link…") {
                    addFromLinkText = ""
                    showingAddFromLink = true
                }
            }
        }
    }

    private func requestDelete(_ paper: Paper) {
        paperPendingDeletion = paper
    }

    private var deleteDialogTitle: String {
        if let paper = paperPendingDeletion {
            return "Delete “\(paper.title)”?"
        }
        return "Delete this item?"
    }

    private var deleteDialogBinding: Binding<Bool> {
        Binding(
            get: { paperPendingDeletion != nil },
            set: { if !$0 { paperPendingDeletion = nil } }
        )
    }

    private func deletePaper(_ paper: Paper) {
        if playback.paper?.id == paper.id {
            playback.stop()
        }
        coverService.invalidate(paperID: paper.id)
        libraryStore.delete(paper: paper)
    }

    private var renameAlertBinding: Binding<Bool> {
        Binding(
            get: { renameTargetCollection != nil },
            set: { if !$0 { renameTargetCollection = nil } }
        )
    }

    private var errorAlertBinding: Binding<Bool> {
        Binding(
            get: { libraryStore.lastError != nil || importPickerError != nil },
            set: {
                if !$0 {
                    libraryStore.lastError = nil
                    importPickerError = nil
                }
            }
        )
    }
}

// MARK: - Navigation Target

struct PaperNavigationTarget: Hashable, Identifiable {
    var id: String { "\(paperID.uuidString)-\(autoPlay)-\(initialBlockID ?? "")" }
    let paperID: UUID
    let autoPlay: Bool
    let initialBlockID: String?

    init(paperID: UUID, autoPlay: Bool, initialBlockID: String? = nil) {
        self.paperID = paperID
        self.autoPlay = autoPlay
        self.initialBlockID = initialBlockID
    }
}

// MARK: - Grid Card & List Row

private struct PaperGridCardView: View {
    let paper: Paper
    let entry: CoverEntry
    let progressFraction: Double
    let isPlaying: Bool
    var isSelected: Bool = false

    private var percentText: String {
        let pct = Int((progressFraction * 100).rounded())
        if pct >= 99 { return "Done" }
        if pct > 0 { return "\(pct)%" }
        return "New"
    }

    private static var titleGap: CGFloat {
        #if targetEnvironment(macCatalyst)
        4
        #else
        3
        #endif
    }

    private var cardSpacing: CGFloat {
        #if targetEnvironment(macCatalyst)
        10
        #else
        8
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: cardSpacing) {
            PaperCoverArtView(
                paper: paper,
                entry: entry,
                cornerRadius: 9,
                isPlaying: isPlaying,
                showShadow: true,
                fixedAspect: true
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: isSelected ? 3 : 0)
            )
            .hoverEffect(.lift)

            VStack(alignment: .leading, spacing: Self.titleGap) {
                Text(paper.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if !paper.authors.isEmpty {
                    Text(paper.authors.prefix(2).joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                if progressFraction > 0 {
                    ProgressView(value: progressFraction)
                        .tint(entry.dominantColor?.color ?? .accentColor)
                }

                HStack(spacing: 6) {
                    SourceBadgeView(source: paper.source, compact: true)

                    if let date = paper.documentDate {
                        Text(date.displayText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Text(percentText)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .macRowPadding(2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityDescription)
        .accessibilityHint("Double tap to read, press and hold for options")
    }

    private var accessibilityDescription: String {
        var parts = [paper.title]
        if !paper.authors.isEmpty {
            parts.append("by \(paper.authors.prefix(2).joined(separator: ", "))")
        }
        if let date = paper.documentDate {
            parts.append(date.accessibilityText)
        }
        parts.append(paper.source.badgeLabel)
        let pct = Int((progressFraction * 100).rounded())
        if pct > 0 {
            parts.append("\(pct) percent read")
        }
        return parts.joined(separator: ", ")
    }
}

private struct PaperRowView: View {
    let paper: Paper
    let entry: CoverEntry
    let progressFraction: Double
    let lastOpened: Date
    let collections: [PaperCollection]
    let isPlaying: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .top, spacing: rowSpacing) {
            if !dynamicTypeSize.isAccessibilitySize {
                PaperCoverArtView(
                    paper: paper,
                    entry: entry,
                    cornerRadius: 6,
                    isPlaying: isPlaying,
                    showShadow: true,
                    fixedAspect: true
                )
                .frame(width: 54, height: 73)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(paper.title)
                    .font(.headline)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)

                if !paper.authors.isEmpty {
                    Text(paper.authors.prefix(4).joined(separator: ", "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                }

                if paper.topics != nil {
                    TopicChipsView(topics: paper.topics, limit: 2)
                }

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            SourceBadgeView(source: paper.source, compact: true)
                            if let date = paper.documentDate {
                                Text(date.displayText)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(lastOpened, style: .relative)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if let arxivID = paper.arxivID, !arxivID.isEmpty {
                            Text("arXiv:\(arxivID)")
                                .font(.caption2.monospaced())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.secondary.opacity(0.14)))
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        SourceBadgeView(source: paper.source, compact: true)
                            .fixedSize()

                        if let date = paper.documentDate {
                            Text(date.displayText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        if let arxivID = paper.arxivID, !arxivID.isEmpty {
                            Text("arXiv:\(arxivID)")
                                .font(.caption2.monospaced())
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.secondary.opacity(0.14)))
                        }

                        ForEach(collections.prefix(2)) { col in
                            Text(col.name)
                                .font(.caption2)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                        }

                        Spacer(minLength: 4)

                        Text(lastOpened, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                HStack(spacing: 8) {
                    ProgressView(value: progressFraction)
                        .tint(entry.dominantColor?.color ?? .accentColor)

                    if progressFraction > 0 {
                        Text("\(Int((progressFraction * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .macRowPadding(4)
        .accessibilityElement(children: .combine)
    }

    private var rowSpacing: CGFloat {
        #if targetEnvironment(macCatalyst)
        16
        #else
        12
        #endif
    }
}

// MARK: - Import Queue & Collections Sheet

private struct ImportQueueSectionView: View {
    @Bindable var libraryStore: LibraryStore

    private var hasFailures: Bool {
        libraryStore.importQueue.contains { if case .failed = $0.status { true } else { false } }
    }

    var body: some View {
        content
            // Successful imports clear themselves a few seconds after the queue finishes; failures stay.
            .task(id: libraryStore.isImporting) {
                guard !libraryStore.isImporting, !hasFailures else { return }
                try? await Task.sleep(for: .seconds(5))
                if !libraryStore.isImporting, !hasFailures { libraryStore.clearFinishedQueueItems() }
            }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Imports")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !libraryStore.isImporting {
                    Button("Clear") {
                        libraryStore.clearFinishedQueueItems()
                    }
                    .font(.caption.weight(.semibold))
                }
            }

            ForEach(libraryStore.importQueue) { item in
                HStack(spacing: 10) {
                    statusIcon(for: item.status)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(displayTitle(for: item))
                            .font(.subheadline)
                            .lineLimit(1)

                        Text(statusSubtitle(for: item.status))
                            .font(.caption)
                            .foregroundStyle(isFailed(item.status) ? Color.red : Color.secondary)
                            .lineLimit(2)
                    }

                    Spacer()

                    if isFinished(item.status) {
                        Button {
                            libraryStore.dismissQueueItem(id: item.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .accessibilityLabel("Dismiss import status")
                    }
                }
            }
        }
    }

    private func displayTitle(for item: ImportQueueItem) -> String {
        if case .succeeded(_, let title) = item.status {
            return title
        }
        return item.fileName
    }

    @ViewBuilder
    private func statusIcon(for status: ImportItemStatus) -> some View {
        switch status {
        case .queued:
            Image(systemName: "clock")
                .foregroundStyle(.secondary)
        case .inProgress:
            ProgressView()
                .controlSize(.small)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
        }
    }

    private func statusSubtitle(for status: ImportItemStatus) -> String {
        switch status {
        case .queued: "Queued"
        case .inProgress(let phase): phase.description
        case .succeeded: "Imported"
        case .failed(let message): message
        }
    }

    private func isFailed(_ status: ImportItemStatus) -> Bool {
        if case .failed = status { return true }
        return false
    }

    private func isFinished(_ status: ImportItemStatus) -> Bool {
        switch status {
        case .succeeded, .failed: true
        case .queued, .inProgress: false
        }
    }
}

struct PaperCollectionsSheet: View {
    let paper: Paper
    @Bindable var libraryStore: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Add Collection") {
                    HStack {
                        TextField("Collection name", text: $newName)
                        Button("Add") {
                            if let created = libraryStore.createCollection(name: newName) {
                                libraryStore.togglePaper(paper.id, inCollection: created.id)
                            }
                            newName = ""
                        }
                        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section("Collections") {
                    if libraryStore.collections.isEmpty {
                        Text("No collections yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(libraryStore.collections) { col in
                            let isMember = col.paperIDs.contains(paper.id)
                            Button {
                                libraryStore.togglePaper(paper.id, inCollection: col.id)
                            } label: {
                                HStack {
                                    Text(col.name)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if isMember {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .macListLayout(maxWidth: 720)
            .navigationTitle("Collections")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
    }
}

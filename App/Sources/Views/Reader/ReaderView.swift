import Annotations
import PaperModel
import PDFKit
import SwiftUI
import UIKit

private enum ReaderSegment: Identifiable {
    case block(Block)
    case sectionSummary(id: String, headingBlock: Block, sectionBlocks: [Block])
    case references(id: String, blocks: [Block])

    var id: String {
        switch self {
        case .block(let block): block.id
        case .sectionSummary(let id, _, _): id
        case .references(let id, _): id
        }
    }
}

struct ReaderView: View {
    let paper: Paper
    var autoStartPlayback: Bool = false
    var initialJumpBlockID: String? = nil
    /// Lets the Settings sheet opened from the reader show the same sections as everywhere else.
    var syncService: SyncService? = nil
    /// Called with true when the side panel opens in a window too narrow for it, and with false when it
    /// closes. The Mac's main window answers by folding its library columns away and bringing them back.
    var onSidePanelNeedsRoom: ((Bool) -> Void)? = nil

    @Bindable var libraryStore: LibraryStore
    @Bindable var engineManager: SpeechEngineManager
    @Bindable var playback: PlaybackController
    @Bindable var annotationStore: AnnotationStore

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// The system (outer) scheme: read here, above the reader's own colour-scheme override.
    @Environment(\.colorScheme) private var systemColorScheme
    @State private var isScreenDim = false
    @State private var hasRoomForSidePanel = true

    @State private var hierarchy: ReaderLayout.Hierarchy
    @State private var collapsedHeadingIDs: Set<String>
    @State private var summaryService: SectionSummaryService?
    @State private var qaService: PaperQAService?
    @State private var searchIndex: PaperSearchIndex?

    @State private var showingOutline = false
    @State private var showingAsk = false
    @State private var showingSimilar = false
    @State private var showingPaperInfo = false
    @State private var collectionsTargetPaper: Paper?
    @State private var infoCoverService = CoverService()
    @State private var askSeededBlock: Block?
    @State private var flashedBlockID: String?
    @State private var flashTask: Task<Void, Never>?
    @State private var pendingJumpBlockID: String?
    @State private var showingAppearance = false
    @State private var showingSettings = false
    @State private var pdfSheetPage: PDFPageSelection?
    @State private var contentMode: ReaderContentMode = .reader
    @State private var topVisibleBlockIDs: Set<String> = []
    @State private var visiblePDFPage = 0
    @State private var pdfStartPage = 0
    @State private var inferredPages: [String: Int] = [:]
    @State private var didInferPages = false
    @State private var followNonce = 0
    @State private var isAutoScrollPaused = false
    @AppStorage("reader.fallbackBannerDismissed") private var fallbackBannerDismissed = false
    @State private var didAutoStart = false

    // Annotations & Search UI State
    @State private var showingFindBar = false
    @State private var findQuery = ""
    @State private var findOptions = PaperSearchOptions()
    @State private var findResults: [PaperSearchResult] = []
    @State private var currentFindIndex = 0
    @State private var showFindResultsList = false

    @State private var showingHighlightsSheet = false
    @State private var sentencePopoverTarget: SentencePopoverTarget?
    @State private var existingAnnotationPopover: ExistingAnnotationTarget?
    @State private var noteEditorTarget: NoteEditorTarget?
    @State private var multiBlockStart: Block?
    @State private var statusToastMessage: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var scrollTask: Task<Void, Never>?

    private struct SentencePopoverTarget: Identifiable {
        let id = UUID()
        let blockID: String
        let position: TextPosition
        let anchor: AnnotationAnchor
    }

    private struct ExistingAnnotationTarget: Identifiable {
        let id = UUID()
        let annotation: Annotation
    }

    private struct NoteEditorTarget: Identifiable {
        let id = UUID()
        let annotation: Annotation
    }

    init(
        paper: Paper,
        autoStartPlayback: Bool = false,
        initialJumpBlockID: String? = nil,
        libraryStore: LibraryStore,
        engineManager: SpeechEngineManager,
        playback: PlaybackController,
        syncService: SyncService? = nil,
        annotationStore: AnnotationStore = .shared,
        onSidePanelNeedsRoom: ((Bool) -> Void)? = nil
    ) {
        self.paper = paper
        self.autoStartPlayback = autoStartPlayback
        self.initialJumpBlockID = initialJumpBlockID
        self.libraryStore = libraryStore
        self.engineManager = engineManager
        self.playback = playback
        self.syncService = syncService
        self.annotationStore = annotationStore
        self.onSidePanelNeedsRoom = onSidePanelNeedsRoom

        let initialHierarchy = ReaderLayout.analyze(paper: paper)
        self._hierarchy = State(initialValue: initialHierarchy)
        self._collapsedHeadingIDs = State(
            initialValue: Self.loadCollapsedHeadingIDs(for: paper.id, hierarchy: initialHierarchy)
        )
    }

    private var theme: ReaderTheme {
        let prefs = engineManager.readerPreferences
        return prefs.theme.resolved(dimLight: prefs.dimLight, isDim: isScreenDim, systemScheme: systemColorScheme)
    }

    private func updateScreenDim() {
        let prefs = engineManager.readerPreferences
        guard prefs.theme == .auto, prefs.dimLight else {
            if isScreenDim { isScreenDim = false }
            return
        }
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let brightness = scene?.screen.brightness else { return }
        let t = ReaderTheme.dimThresholds(for: systemColorScheme)
        if isScreenDim, brightness > t.leave { isScreenDim = false }
        else if !isScreenDim, brightness < t.enter { isScreenDim = true }
    }

    private var effectiveFontSize: Double {
        let base = engineManager.readerPreferences.fontSize
        return horizontalSizeClass == .regular ? base + 2.0 : base
    }

    private var lineSpacing: Double {
        engineManager.readerPreferences.lineSpacing
    }

    private var horizontalPadding: CGFloat {
        horizontalSizeClass == .regular ? 24 : 18
    }

    private var paperDirectory: URL {
        libraryStore.paperDirectory(for: paper.id)
    }

    private var hasOriginalPDF: Bool {
        paper.source != .epub && FileManager.default.fileExists(atPath: libraryStore.originalPDFURL(for: paper.id).path)
    }

    @Environment(\.macWindowIsFullScreen) private var macWindowIsFullScreen
    @State private var pdfPageCount = 0
    @State private var scrubFraction: Double?
    @State private var scrubClearTask: Task<Void, Never>?
    @Environment(\.openWindow) private var openWindow

    private var fullScreen: ReaderFullScreen { ReaderFullScreen.shared }
    /// Full screen: custom full screen on iPhone/iPad, the window's system full screen on the Mac.
    private var isFullScreen: Bool {
        #if targetEnvironment(macCatalyst)
        macWindowIsFullScreen
        #else
        fullScreen.isActive
        #endif
    }
    private var isPDFMode: Bool { contentMode == .pdf && hasOriginalPDF }

    private var pdfFileURL: URL {
        let annotated = annotationStore.annotatedPDFURL(for: paper.id)
        if FileManager.default.fileExists(atPath: annotated.path) { return annotated }
        return libraryStore.originalPDFURL(for: paper.id)
    }

    private func toggleFullScreen() {
        #if targetEnvironment(macCatalyst)
        MacFullScreen.toggle()
        #else
        withAnimation(.easeInOut(duration: 0.25)) { fullScreen.isActive.toggle() }
        #endif
    }

    /// Tap-to-toggle is for iPhone and iPad; on the Mac the system owns full screen.
    private func toggleFullScreenFromTap() {
        #if !targetEnvironment(macCatalyst)
        toggleFullScreen()
        #endif
    }

    private static var isMac: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        false
        #endif
    }

    // MARK: - Focus footer

    /// Section the reader is in: the last heading at or before the first visible block.
    private var currentHeading: (id: String, title: String)? {
        let anchor = (playback.paper?.id == paper.id && playback.isPlaying ? playback.currentBlockID : nil) ?? topVisibleBlockID
        guard let anchor else { return nil }
        var heading: (id: String, title: String)?
        for block in paper.blocks {
            if case .heading(_, _, let text) = block.kind { heading = (block.id, HeadingTitle.display(text)) }
            if block.id == anchor { break }
        }
        return heading
    }

    private var currentSectionTitle: String? { currentHeading?.title }
    private var currentHeadingID: String? { currentHeading?.id }

    /// Block-based position (index of the current block among the displayed blocks, centred in its slot), so the
    /// thumb agrees with `seekReader`. Falls back to stored progress when no block is known.
    private var focusFraction: Double {
        let blocks = hierarchy.displayBlocks
        let count = blocks.count
        let loaded = playback.paper?.id == paper.id && !playback.utterances.isEmpty
        let anchorID: String? = (loaded ? playback.currentBlockID : nil) ?? topVisibleBlockID
        if count > 0, let anchorID, let idx = blocks.firstIndex(where: { $0.id == anchorID }) {
            return (Double(idx) + 0.5) / Double(count)
        }
        if loaded { return playback.progressFraction }
        return libraryStore.progressFraction(for: paper)
    }

    @ViewBuilder
    private func bottomPlayerBar(proxy: ScrollViewProxy) -> some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 8) {
                MiniPlayerBar(playback: playback) {
                    if playback.paper?.id == paper.id, let blockID = playback.currentBlockID {
                        isAutoScrollPaused = false
                        let didExpand = expandSectionsContaining(blockID: blockID, includeSelfIfHeading: true)
                        scrollToBlock(blockID, anchor: .center, proxy: proxy, didExpand: didExpand)
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))

                if isFullScreen {
                    focusFooter(proxy: proxy)
                        .transition(.opacity)
                }
            }
        }
    }

    private func focusFooterText(fraction overrideFraction: Double? = nil) -> String {
        if isPDFMode {
            let total = max(pdfPageCount, 1)
            return "Page \(min(visiblePDFPage + 1, total)) of \(total)"
        }
        var parts: [String] = []
        if let section = currentSectionTitle, !section.isEmpty { parts.append(section) }
        let loaded = playback.paper?.id == paper.id && !playback.utterances.isEmpty
        let fraction = overrideFraction ?? focusFraction
        var progress = "\(Int((fraction * 100).rounded()))%"
        if loaded, overrideFraction == nil, let seconds = playback.estimatedRemainingSeconds {
            progress += " \u{00B7} \(ListeningTime.text(seconds: seconds)) left"
        }
        parts.append(progress)
        return parts.joined(separator: "  \u{2014}  ")
    }

    private func focusFooter(proxy: ScrollViewProxy) -> some View {
        let text = focusFooterText(fraction: scrubFraction)
        return VStack(spacing: 6) {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if !isPDFMode, paper.blocks.count > 1 {
                focusScrubber(proxy: proxy)
            }
        }
        .frame(maxWidth: 680)
        .padding(.horizontal, 24)
        .padding(.vertical, 6)
        .task(id: isPDFMode) {
            if isPDFMode, pdfPageCount == 0 {
                pdfPageCount = PDFDocument(url: pdfFileURL)?.pageCount ?? 0
            }
        }
        .onDisappear { clearScrub() }
        .onChange(of: paper.id) { _, _ in clearScrub() }
        .accessibilityElement(children: .contain)
    }

    private func clearScrub() {
        scrubClearTask?.cancel()
        scrubClearTask = nil
        scrubFraction = nil
    }

    /// Slim progress bar under the footer text. Click or drag to jump the reader (and playback) to that fraction of the blocks.
    private func focusScrubber(proxy: ScrollViewProxy) -> some View {
        let shown = min(max(scrubFraction ?? focusFraction, 0), 1)
        let touchHeight: CGFloat = Self.isMac ? 20 : 44
        return GeometryReader { geo in
            let width = max(geo.size.width, 1)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.25))
                    .frame(height: scrubFraction == nil ? 4 : 6)
                Capsule().fill(theme.accentColor)
                    .frame(width: max(4, width * shown), height: scrubFraction == nil ? 4 : 6)
            }
            .frame(width: width, height: geo.size.height, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        scrubClearTask?.cancel()
                        scrubFraction = min(max(value.location.x / width, 0), 1)
                    }
                    .onEnded { value in
                        let fraction = min(max(value.location.x / width, 0), 1)
                        scrubFraction = fraction
                        seekReader(toFraction: fraction, proxy: proxy)
                        // Hold the scrubbed value until the scroll and playback position have caught up.
                        scrubClearTask?.cancel()
                        scrubClearTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(600))
                            guard !Task.isCancelled else { return }
                            scrubFraction = nil
                        }
                    }
            )
        }
        .frame(height: touchHeight)
        .accessibilityElement()
        .accessibilityLabel("Reading position")
        .accessibilityValue("\(Int((focusFraction * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            let count = hierarchy.displayBlocks.count
            guard count > 0 else { return }
            let step = max(1, Int((Double(count) * 0.05).rounded()))
            let current = min(count - 1, max(0, Int(focusFraction * Double(count))))
            let target = min(count - 1, max(0, current + (direction == .increment ? step : -step)))
            seekReader(toFraction: (Double(target) + 0.5) / Double(count), proxy: proxy)
        }
        .animation(.easeOut(duration: 0.12), value: scrubFraction == nil)
    }

    private func seekReader(toFraction fraction: Double, proxy: ScrollViewProxy) {
        let blocks = hierarchy.displayBlocks
        let count = blocks.count
        guard count > 0 else { return }
        let index = min(count - 1, max(0, Int(fraction * Double(count))))
        let blockID = blocks[index].id
        let loaded = playback.paper?.id == paper.id && !playback.utterances.isEmpty
        if loaded {
            let ids = Set(blocks[index...].map(\.id))
            if let utteranceIndex = playback.utterances.firstIndex(where: { ids.contains($0.blockID) }) {
                playback.jumpToUtterance(at: utteranceIndex, autoPlay: playback.isPlaying)
            }
        }
        isAutoScrollPaused = !(loaded && playback.isPlaying)
        let didExpand = expandSectionsContaining(blockID: blockID, includeSelfIfHeading: true)
        // Reference runs render as one "refs-" segment; scroll to that group's ID.
        var targetID = blockID
        for segment in segments {
            if case .references(let groupID, let refBlocks) = segment, refBlocks.contains(where: { $0.id == blockID }) {
                targetID = groupID
                break
            }
        }
        scrollToBlock(targetID, anchor: .top, proxy: proxy, didExpand: didExpand)
    }

    /// First block on screen in reading order (top of the reader).
    private var topVisibleBlockID: String? {
        paper.blocks.first(where: { topVisibleBlockIDs.contains($0.id) })?.id
    }

    private func pageOf(blockID: String) -> Int? {
        PDFPageMapping.pageIndex(forBlockID: blockID, in: paper.blocks, inferred: inferredPages)
    }

    /// Papers imported before blocks carried a page get one from the PDF's own text.
    private func inferPagesIfNeeded() {
        guard !didInferPages else { return }
        didInferPages = true
        let missing = paper.blocks.contains { $0.pageIndex == nil && PDFPageMapping.searchSnippet(for: $0) != nil }
        guard missing, let doc = PDFDocument(url: libraryStore.originalPDFURL(for: paper.id)) else { return }
        let texts = (0..<doc.pageCount).map { doc.page(at: $0)?.string ?? "" }
        inferredPages = PDFPageMapping.inferPageIndices(blocks: paper.blocks, pageTexts: texts)
    }

    private func contentModeBinding(proxy: ScrollViewProxy) -> Binding<ReaderContentMode> {
        Binding(
            get: { contentMode },
            set: { switchContentMode(to: $0, proxy: proxy) }
        )
    }

    private func switchContentMode(to mode: ReaderContentMode, proxy: ScrollViewProxy) {
        guard mode != contentMode else { return }
        if mode == .pdf {
            inferPagesIfNeeded()
            let speaking = playback.paper?.id == paper.id && playback.isPlaying
            let anchorID = (speaking ? playback.currentBlockID : nil) ?? topVisibleBlockID
            pdfStartPage = anchorID.flatMap(pageOf(blockID:)) ?? 0
            visiblePDFPage = pdfStartPage
            withAnimation(.easeInOut(duration: 0.2)) { contentMode = .pdf }
        } else {
            withAnimation(.easeInOut(duration: 0.2)) { contentMode = .reader }
            if let id = PDFPageMapping.firstBlockID(onPage: visiblePDFPage, in: paper.blocks, inferred: inferredPages) {
                let didExpand = expandSectionsContaining(blockID: id, includeSelfIfHeading: true)
                scrollToBlock(id, anchor: .top, proxy: proxy, didExpand: didExpand)
            }
        }
    }

    private var pdfFollowTarget: PDFFollowTarget? {
        guard playback.paper?.id == paper.id,
              let utterance = playback.currentUtterance,
              let page = pageOf(blockID: utterance.blockID) else { return nil }
        return PDFFollowTarget(
            page: page,
            sentence: utterance.spokenText,
            mayScroll: !isAutoScrollPaused,
            nonce: followNonce
        )
    }

    private var activePaper: Paper {
        libraryStore.papers.first(where: { $0.id == paper.id }) ?? paper
    }

    private var sourceLabel: String {
        switch activePaper.source {
        case .arxivHTML: "arXiv HTML"
        case .pdfOnDevice: "On-Device PDF"
        case .epub: "EPUB"
        }
    }

    private var footnotesByID: [String: Footnote] {
        Dictionary(uniqueKeysWithValues: paper.footnotes.map { ($0.id, $0) })
    }

    private var outlineEntries: [OutlineEntry] {
        hierarchy.displayBlocks.compactMap { block in
            guard case .heading(let level, let number, let text) = block.kind else { return nil }
            return OutlineEntry(id: block.id, level: level, number: number, text: HeadingTitle.display(text), pageIndex: block.pageIndex)
        }
    }

    private var collapsibleHeadingSet: Set<String> {
        Set(hierarchy.collapsibleHeadingIDs)
    }

    private var canCollapseAnySection: Bool {
        !hierarchy.collapsibleHeadingIDs.isEmpty &&
        collapsedHeadingIDs.count < hierarchy.collapsibleHeadingIDs.count
    }

    private var canExpandAnySection: Bool {
        !collapsedHeadingIDs.isEmpty
    }

    private var activeFocusBlockID: String? {
        guard engineManager.readerPreferences.focusMode,
              playback.isPlaying,
              playback.paper?.id == paper.id else {
            return nil
        }
        return playback.currentBlockID
    }

    private var paperAnnotations: [Annotation] {
        annotationStore.annotations(for: paper.id)
    }

    private var segmentsByBlockID: [String: [(annotation: Annotation, segment: ResolvedAnchorSegment)]] {
        annotationStore.resolvedSegmentsByBlockID(for: paper)
    }

    private var searchResultsByBlockID: [String: [PaperSearchResult]] {
        Dictionary(grouping: findResults, by: \.blockID)
    }

    private var currentFindResultID: String? {
        guard findResults.indices.contains(currentFindIndex) else { return nil }
        return findResults[currentFindIndex].id
    }

    private var shouldShowPaperSummaryCard: Bool {
        guard engineManager.readerPreferences.showSummaries,
              let service = summaryService else {
            return false
        }
        return service.canShowPaperSummary(for: paper)
    }

    private var segments: [ReaderSegment] {
        var result: [ReaderSegment] = []
        var refBuffer: [Block] = []

        func flushRefs() {
            guard !refBuffer.isEmpty else { return }
            let groupID = "refs-\(refBuffer[0].id)"
            result.append(.references(id: groupID, blocks: refBuffer))
            refBuffer.removeAll()
        }

        for block in hierarchy.displayBlocks {
            let parents = hierarchy.parentHeadingIDsByBlockID[block.id] ?? []
            if parents.contains(where: { collapsedHeadingIDs.contains($0) }) {
                continue
            }

            if case .reference = block.kind, parents.isEmpty {
                refBuffer.append(block)
                continue
            }

            flushRefs()
            result.append(.block(block))

            if case .heading(let level, _, _) = block.kind,
               level <= 1,
               !collapsedHeadingIDs.contains(block.id),
               engineManager.readerPreferences.showSummaries,
               let service = summaryService,
               let sectionBlocks = hierarchy.blocksByLevel1HeadingID[block.id],
               service.canShowSectionSummary(headingBlock: block, sectionBlocks: sectionBlocks) {
                result.append(.sectionSummary(
                    id: "summary-\(block.id)",
                    headingBlock: block,
                    sectionBlocks: sectionBlocks
                ))
            }
        }
        flushRefs()
        return result
    }

    private var shouldShowFallbackBanner: Bool {
        guard !fallbackBannerDismissed else { return false }
        let choice: VoiceEngineChoice = engineManager.selectedEngineChoice == .pocket ? .pocket : .kokoro
        if engineManager.selectedEngineChoice == .kokoro || engineManager.selectedEngineChoice == .pocket {
            if case .ready = engineManager.state(for: choice) {
                return false
            }
            return true
        }
        return playback.isUsingFallbackEngine
    }

    private var canHighlightCurrentSpoken: Bool {
        playback.paper?.id == paper.id && playback.currentUtterance != nil
    }

    var body: some View {
        ScrollViewReader { proxy in
            HStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    theme.backgroundColor
                        .ignoresSafeArea()

                    VStack(spacing: 0) {
                        if showingFindBar && !isPDFMode {
                            InPaperFindBar(
                                query: $findQuery,
                                options: $findOptions,
                                results: findResults,
                                currentResultIndex: $currentFindIndex,
                                showResultsList: $showFindResultsList,
                                onSelectResult: { idx in
                                    jumpToFindResult(at: idx, proxy: proxy)
                                },
                                onDismiss: {
                                    closeFindBar()
                                }
                            )
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        if let startBlock = multiBlockStart {
                            multiBlockSelectionBanner(startBlock: startBlock)
                        }

                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                if shouldShowFallbackBanner {
                                    fallbackBanner
                                }

                                if let error = playback.playbackError {
                                    errorBanner(error)
                                }

                                paperHeader
                                    .opacity(activeFocusBlockID == nil ? 1.0 : 0.35)

                                Divider()
                                    .opacity(activeFocusBlockID == nil ? 0.4 : 0.18)

                                if shouldShowPaperSummaryCard, let service = summaryService {
                                    SummaryCardView(
                                        title: "Paper in short",
                                        summary: service.summary(for: SectionSummaryService.paperSummaryKey),
                                        isLoading: service.isLoading(key: SectionSummaryService.paperSummaryKey),
                                        theme: theme,
                                        fontSize: effectiveFontSize,
                                        lineSpacing: lineSpacing,
                                        isPaperOverview: true
                                    )
                                    .opacity(activeFocusBlockID == nil ? 1.0 : 0.35)
                                    .onAppear {
                                        service.ensurePaperSummary(for: paper)
                                    }
                                }

                                LazyVStack(alignment: .leading, spacing: 16) {
                                    ForEach(segments) { segment in
                                        segmentView(segment, proxy: proxy)
                                    }
                                }
                                .scrollTargetLayout()
                                .animation(.easeInOut(duration: 0.25), value: activeFocusBlockID)
                            }
                            .frame(maxWidth: 680, alignment: .leading)
                            .padding(.horizontal, horizontalPadding)
                            .padding(.top, 12)
                            .padding(.bottom, 24)
                            .frame(maxWidth: .infinity)
                            .background {
                                // Empty space (margins, gaps) brings the chrome back from full screen.
                                Color.clear
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        if isFullScreen { toggleFullScreenFromTap() }
                                    }
                            }
                        }
                        .scrollIndicators(isFullScreen || Self.isMac ? .visible : .automatic)
                        .scrollEdgeEffectStyle(.hard, for: .bottom)
                        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.2) { ids in
                            topVisibleBlockIDs = Set(ids)
                        }
                        .onScrollPhaseChange { _, newPhase in
                            if newPhase == .interacting && playback.isPlaying {
                                isAutoScrollPaused = true
                            }
                        }
                        .onChange(of: playback.currentBlockID) { _, newBlockID in
                            guard playback.paper?.id == paper.id, let newBlockID else { return }
                            let didExpand = expandSectionsContaining(blockID: newBlockID, includeSelfIfHeading: true)
                            guard !isAutoScrollPaused, pendingJumpBlockID == nil else { return }
                            scrollToBlock(newBlockID, anchor: .center, proxy: proxy, didExpand: didExpand)
                        }
                    }
                    .opacity(isPDFMode ? 0 : 1)
                    .allowsHitTesting(!isPDFMode)
                    .accessibilityHidden(isPDFMode)

                    if isPDFMode {
                        EmbeddedPDFView(
                            url: pdfFileURL,
                            initialPage: pdfStartPage,
                            follow: pdfFollowTarget,
                            onPageChange: { visiblePDFPage = $0 },
                            onUserScroll: {
                                if playback.isPlaying { isAutoScrollPaused = true }
                            },
                            onTap: { toggleFullScreenFromTap() }
                        )
                        .ignoresSafeArea(edges: isFullScreen ? .all : .bottom)
                        .transition(.opacity)
                    }

                }
                .overlay(alignment: .bottom) {
                    // Transient notices float just above the player without resizing the inset.
                    VStack(spacing: 8) {
                        if let statusToastMessage {
                            Text(statusToastMessage)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .glassEffect(.regular, in: .capsule)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        if isAutoScrollPaused,
                           playback.paper?.id == paper.id,
                           let blockID = playback.currentBlockID {
                            Button {
                                isAutoScrollPaused = false
                                if isPDFMode {
                                    followNonce += 1
                                } else {
                                    let didExpand = expandSectionsContaining(blockID: blockID, includeSelfIfHeading: true)
                                    scrollToBlock(blockID, anchor: .center, proxy: proxy, didExpand: didExpand)
                                }
                            } label: {
                                Label("Jump to Current", systemImage: "arrow.down.to.line")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .padding(.bottom, 8)
                }
                // The player is a bottom safe-area bar rather than an overlay: the last lines come
                // to rest above it, and the scroll edge effect masks text that passes beneath.
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    bottomPlayerBar(proxy: proxy)
                }
                .background(
                    PencilInteractionBridgeView(
                        onToggleHighlighterEraser: {
                            annotationStore.togglePencilHighlighterOrEraser()
                            showToast(annotationStore.isPencilEraserActive ? "Pencil: Eraser" : "Pencil: Highlighter")
                        }
                    )
                    .frame(width: 0, height: 0)
                )

                if usesSidePanel && (showingAsk || showingHighlightsSheet) {
                    Divider()
                    sidePanel(proxy: proxy)
                        .frame(width: Self.isMac ? 420 : 380)
                        .background(Color(.systemBackground))
                        .transition(.move(edge: .trailing))
                }
            }
            // minWidth 0 reports the width on offer rather than the width the contents would like.
            .frame(minWidth: 0, maxWidth: .infinity)
            .onGeometryChange(for: Bool.self) { $0.size.width >= Self.sidePanelMinimumWidth } action: { hasRoom in
                hasRoomForSidePanel = hasRoom
                // The library columns were brought back beside an open panel: nothing fits any more.
                if !hasRoom, onSidePanelNeedsRoom != nil { closeSidePanel() }
            }
            .onChange(of: showingAsk || showingHighlightsSheet) { _, isOpen in
                if !isOpen || !hasRoomForSidePanel { onSidePanelNeedsRoom?(isOpen) }
            }
            .macContentTint(theme.accentColor)
            .navigationTitle(paper.title)
            .navigationBarTitleDisplayMode(.inline)
            #if targetEnvironment(macCatalyst)
            .toolbarVisibility(.automatic, for: .navigationBar)
            #else
            .toolbarVisibility(isFullScreen ? .hidden : .automatic, for: .navigationBar)
            #endif
            .statusBarHidden(isFullScreen)
            .persistentSystemOverlays(isFullScreen ? .hidden : .automatic)
            .background {
                // Lives outside the toolbar so the shortcut still works while the toolbar is hidden.
                #if !targetEnvironment(macCatalyst)
                if ReaderFullScreen.isSupported {
                    Button("Toggle Full Screen") { toggleFullScreen() }
                        .keyboardShortcut("f", modifiers: [.control, .command])
                        .opacity(0)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
                #endif
            }
            .toolbar {
                // Only frequent actions get a button, so the paper title keeps its room. Reader/PDF, Notes,
                // full screen and the spoken-sentence highlighter live in ⋯, and on iPhone so do
                // Contents and Appearance.
                if horizontalSizeClass == .regular {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showingOutline = true
                        } label: {
                            Image(systemName: "list.bullet.indent")
                        }
                        .accessibilityLabel("Contents")
                        .popover(isPresented: outlineBinding(asPopover: true)) {
                            outline(proxy: proxy, isPopover: true)
                                .frame(minWidth: 340, idealWidth: 380, minHeight: 360, idealHeight: 560)
                        }
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            showingFindBar.toggle()
                            if !showingFindBar { clearFindState() }
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("Find in paper")

                    if horizontalSizeClass == .regular {
                        Button {
                            showingAppearance = true
                        } label: {
                            Image(systemName: "textformat.size")
                        }
                        .accessibilityLabel("Reading Appearance")

                        Button {
                            toggleAsk()
                        } label: {
                            Image(systemName: "sparkles")
                        }
                        .accessibilityLabel("Ask about this paper")
                    } else {
                        Button {
                            askSeededBlock = nil
                            showingAsk = true
                        } label: {
                            Image(systemName: "sparkles")
                        }
                        .accessibilityLabel("Ask about this paper")
                    }
                }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        if hasOriginalPDF {
                            Picker("View", selection: contentModeBinding(proxy: proxy)) {
                                ForEach(ReaderContentMode.allCases) { Text($0.rawValue).tag($0) }
                            }
                            .pickerStyle(.inline)
                        }
                        if horizontalSizeClass != .regular {
                            Button("Contents", systemImage: "list.bullet.indent") {
                                showingOutline = true
                            }
                        }
                        Button("Notes", systemImage: "note.text") {
                            toggleNotes()
                        }
                        if canHighlightCurrentSpoken {
                            Button("Highlight Spoken Sentence", systemImage: "highlighter") {
                                highlightCurrentSpokenSentence()
                            }
                        }
                        if horizontalSizeClass != .regular {
                            Button("Reading Appearance", systemImage: "textformat.size") {
                                showingAppearance = true
                            }
                        }
                        if ReaderFullScreen.isSupported {
                            Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                                toggleFullScreen()
                            }
                        }
                        Divider()
                        Button("Similar Papers", systemImage: "sparkles.rectangle.stack") {
                            showingSimilar = true
                        }
                        Button("Paper Info", systemImage: "info.circle") {
                            showingPaperInfo = true
                        }
                        Divider()

                        if canCollapseAnySection {
                            Button("Collapse All Sections", systemImage: "rectangle.compress.vertical") {
                                collapseAllSections()
                            }
                        }
                        if canExpandAnySection {
                            Button("Expand All Sections", systemImage: "rectangle.expand.vertical") {
                                expandAllSections()
                            }
                        }

                        if !hierarchy.collapsibleHeadingIDs.isEmpty {
                            Divider()
                        }

                        ShareLink(
                            item: PaperPackageTransferable(paper: paper, paperDirectory: paperDirectory),
                            preview: SharePreview(paper.title, icon: Image(systemName: "doc.richtext"))
                        ) {
                            Label("Share .papervoice", systemImage: "square.and.arrow.up")
                        }

                        if hasOriginalPDF {
                            // arXiv papers can switch between the HTML and PDF conversions;
                            // anything else (books, other PDFs) can be converted again with the current parser.
                            if paper.source == .arxivHTML || paper.arxivID != nil {
                                let altSource: ImportSource = (paper.source == .arxivHTML) ? .pdfOnDevice : .arxivHTML
                                Button(
                                    altSource == .arxivHTML ? "Re-import via arXiv HTML" : "Re-import via On-Device PDF",
                                    systemImage: "arrow.triangle.2.circlepath"
                                ) {
                                    Task { await reimportAndReload(using: altSource) }
                                }
                                .disabled(libraryStore.isImporting)
                            }
                            if paper.source == .pdfOnDevice {
                                Button("Convert PDF Again", systemImage: "arrow.clockwise.circle") {
                                    Task { await reimportAndReload(using: .pdfOnDevice) }
                                }
                                .disabled(libraryStore.isImporting)
                            }
                        }

                        Divider()

                        Button("Voice & Speed…", systemImage: "speaker.wave.2") {
                            #if targetEnvironment(macCatalyst)
                            MacSettingsWindow.open(using: openWindow, pane: .voice)
                            #else
                            showingSettings = true
                            #endif
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More actions")
                    .popover(isPresented: $showingAppearance) {
                        ReaderAppearancePopover(
                            preferences: $engineManager.readerPreferences,
                            annotationStore: annotationStore,
                            isSummaryModelAvailable: SectionSummaryService.isModelAvailable
                        )
                        .presentationCompactAdaptation(.popover)
                        .presentationSizing(.fitted)
                    }
                }
            }
            .focusedSceneValue(\.readerCommandActions, ReaderCommandActions(
                togglePlayPause: {
                    isAutoScrollPaused = false
                    playback.togglePlayPause()
                },
                previousSentence: {
                    isAutoScrollPaused = false
                    playback.previousSentence()
                },
                nextSentence: {
                    isAutoScrollPaused = false
                    playback.nextSentence()
                },
                previousSection: {
                    isAutoScrollPaused = false
                    playback.previousSection()
                },
                nextSection: {
                    isAutoScrollPaused = false
                    playback.nextSection()
                },
                toggleFindInPaper: {
                    withAnimation(.snappy(duration: 0.2)) {
                        showingFindBar.toggle()
                        if !showingFindBar { clearFindState() }
                    }
                },
                highlightCurrentSentence: {
                    highlightCurrentSpokenSentence()
                },
                toggleOriginalPDF: hasOriginalPDF ? {
                    switchContentMode(to: contentMode == .pdf ? .reader : .pdf, proxy: proxy)
                } : nil,
                dismissSheet: {
                    dismissTopmostReaderOverlay()
                },
                showContents: { showingOutline = true },
                toggleAsk: { toggleAsk() },
                toggleNotes: { toggleNotes() },
                showPaperInfo: { showingPaperInfo = true },
                showSimilarPapers: { showingSimilar = true }
            ))
            .popover(item: $sentencePopoverTarget) { target in
                sentenceActionPopover(target: target)
                    .presentationCompactAdaptation(.popover)
            }
            .popover(item: $existingAnnotationPopover) { target in
                HighlightColorMenu(
                    selectedColor: target.annotation.kind.color,
                    isUnderline: target.annotation.kind.isUnderline,
                    showNoteAction: true,
                    showDeleteAction: true,
                    issueStatus: target.annotation.issue?.status,
                    onMarkIssue: {
                        annotationStore.markAsIssue(target.annotation, paper: paper)
                        existingAnnotationPopover = nil
                        showToast("Marked as Issue")
                    },
                    onSetIssueStatus: { status in
                        annotationStore.setIssueStatus(id: target.annotation.id, status: status, paper: paper)
                        existingAnnotationPopover = nil
                        showToast(status == .resolved ? "Issue Resolved" : "Issue Reopened")
                    },
                    onClearIssue: {
                        annotationStore.clearIssue(id: target.annotation.id, paper: paper)
                        existingAnnotationPopover = nil
                    },
                    onSelectKind: { newKind in
                        annotationStore.updateKind(id: target.annotation.id, kind: newKind, paper: paper)
                        existingAnnotationPopover = nil
                    },
                    onAddNote: {
                        let item = target.annotation
                        existingAnnotationPopover = nil
                        noteEditorTarget = NoteEditorTarget(annotation: item)
                    },
                    onDelete: {
                        annotationStore.deleteAnnotation(id: target.annotation.id, paper: paper)
                        existingAnnotationPopover = nil
                    }
                )
                .presentationCompactAdaptation(.popover)
            }
            .sheet(isPresented: $showingPaperInfo) {
                PaperDetailSheet(
                    paper: paper,
                    libraryStore: libraryStore,
                    coverService: infoCoverService,
                    playback: playback,
                    onManageCollections: {
                        showingPaperInfo = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(250))
                            collectionsTargetPaper = paper
                        }
                    }
                )
            }
            .sheet(item: $collectionsTargetPaper) { target in
                PaperCollectionsSheet(paper: target, libraryStore: libraryStore)
            }
            .sheet(isPresented: $showingSimilar) {
                SimilarPapersView(paper: paper, libraryStore: libraryStore, linkService: LinkImportService.shared)
            }
            .sheet(item: $noteEditorTarget) { target in
                NoteEditorSheet(
                    excerpt: target.annotation.anchor.textQuote.exact,
                    paper: paper,
                    annotation: target.annotation,
                    onSave: { updated in
                        annotationStore.upsert(updated, paper: paper)
                    },
                    onDelete: {
                        annotationStore.deleteAnnotation(id: target.annotation.id, paper: paper)
                    }
                )
            }
            .sheet(isPresented: notesSheetBinding) {
                NavigationStack {
                    AnnotationsListView(
                        papers: [paper],
                        scopedPaper: paper,
                        annotationStore: annotationStore,
                        onJumpToAnnotation: { _, item in
                            showingHighlightsSheet = false
                            pendingJumpBlockID = item.anchor.start.blockID
                        }
                    )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showingHighlightsSheet = false }
                        }
                    }
                }
                .macSheetFrame(minWidth: 560, minHeight: 520, idealWidth: 640, idealHeight: 640)
            }
            .sheet(isPresented: outlineBinding(asPopover: false)) {
                outline(proxy: proxy, isPopover: false)
            }
            .sheet(item: $pdfSheetPage) { selection in
                PDFPageSheet(
                    pdfURL: libraryStore.originalPDFURL(for: paper.id),
                    initialPageIndex: selection.pageIndex,
                    annotatedPDFURL: annotationStore.annotatedPDFURL(for: paper.id),
                    inkSidecarURL: annotationStore.pdfInkSidecarURL(for: paper.id),
                    paper: paper,
                    annotations: paperAnnotations
                )
            }
            .sheet(isPresented: $showingSettings) {
                SettingsScreen(
                    engineManager: engineManager,
                    playback: playback,
                    libraryStore: libraryStore,
                    syncService: syncService,
                    initialPane: .voice
                )
            }
            .sheet(isPresented: askSheetBinding) {
                askPanelContent(proxy: proxy, isSidePanel: false)
                    .presentationDetents([.medium, .large])
                    .macSheetFrame(minWidth: 520, minHeight: 420, idealWidth: 560, idealHeight: 680)
            }
            .onChange(of: showingAsk) { _, shown in
                if shown { showingHighlightsSheet = false }
            }
            .onChange(of: showingHighlightsSheet) { _, shown in
                if shown { showingAsk = false }
            }
            .onChange(of: pendingJumpBlockID) { _, blockID in
                guard let blockID else { return }
                pendingJumpBlockID = nil
                jumpToCitedBlock(blockID, proxy: proxy)
            }
            .onChange(of: findQuery) { _, _ in
                runFindSearch(proxy: proxy)
            }
            .onChange(of: findOptions) { _, _ in
                runFindSearch(proxy: proxy)
            }
        }
        .environment(\.colorScheme, theme.readerColorScheme ?? systemColorScheme)
        .toolbarColorScheme(theme.readerColorScheme, for: .navigationBar)
        .tint(Self.isMac ? nil : theme.accentColor)
        .onAppear { updateScreenDim() }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.brightnessDidChangeNotification)) { _ in
            updateScreenDim()
        }
        .onChange(of: engineManager.readerPreferences.theme) { _, _ in updateScreenDim() }
        .onChange(of: engineManager.readerPreferences.dimLight) { _, _ in updateScreenDim() }
        .onChange(of: systemColorScheme) { _, _ in updateScreenDim() }
        .onChange(of: paper) { _, newPaper in
            let updated = ReaderLayout.analyze(paper: newPaper)
            hierarchy = updated
            collapsedHeadingIDs = Self.loadCollapsedHeadingIDs(for: newPaper.id, hierarchy: updated)
            searchIndex = PaperSearchIndex(paper: newPaper)
            annotationStore.loadAnnotations(for: newPaper)
            summaryService?.cancelAll()
            summaryService = SectionSummaryService(
                paperID: newPaper.id,
                paperDirectory: libraryStore.paperDirectory(for: newPaper.id)
            )
            qaService?.stopGenerating()
            qaService?.stopSpeaking(resumePaperIfNeeded: false)
            qaService = PaperQAService(
                paper: newPaper,
                paperDirectory: libraryStore.paperDirectory(for: newPaper.id)
            )
        }
        .onDisappear {
            fullScreen.isActive = false
            summaryService?.cancelAll()
            qaService?.stopGenerating()
            qaService?.stopSpeaking(resumePaperIfNeeded: false)
            flashTask?.cancel()
            toastTask?.cancel()
            scrollTask?.cancel()
        }
        .task(id: paper.id) {
            #if DEBUG
            ReaderLayout.verifySelfCheckOnce()
            #endif
            searchIndex = PaperSearchIndex(paper: paper)
            annotationStore.loadAnnotations(for: paper)
            if summaryService?.paperID != paper.id {
                summaryService?.cancelAll()
                summaryService = SectionSummaryService(paperID: paper.id, paperDirectory: paperDirectory)
            }
            if qaService?.paper.id != paper.id {
                qaService?.stopGenerating()
                qaService?.stopSpeaking(resumePaperIfNeeded: false)
                qaService = PaperQAService(paper: paper, paperDirectory: paperDirectory)
            }
            libraryStore.markOpened(paperID: paper.id)
            await playback.load(paper: paper, libraryStore: libraryStore, engineManager: engineManager)
            if playback.paper?.id == paper.id, let activeID = playback.currentBlockID {
                _ = expandSectionsContaining(blockID: activeID, includeSelfIfHeading: true)
            }
            if let initialJumpBlockID {
                pendingJumpBlockID = initialJumpBlockID
            }
            if autoStartPlayback && !didAutoStart {
                didAutoStart = true
                playback.play()
            }
            #if DEBUG && targetEnvironment(simulator)
            await runSimulatorQAHooksIfRequested()
            await runSimulatorAnnotationHooksIfRequested()
            #endif
        }
    }

    // MARK: - Segment View

    @ViewBuilder
    private func segmentView(_ segment: ReaderSegment, proxy: ScrollViewProxy) -> some View {
        switch segment {
        case .block(let block):
            let isCollapsible = collapsibleHeadingSet.contains(block.id)
            let isDimmed = activeFocusBlockID != nil && activeFocusBlockID != block.id
            let blockAnnots = segmentsByBlockID[block.id] ?? []
            let blockSearch = searchResultsByBlockID[block.id] ?? []

            BlockView(
                block: block,
                paperDirectory: paperDirectory,
                activeUtterance: activeUtteranceForReader,
                theme: theme,
                fontSize: effectiveFontSize,
                lineSpacing: lineSpacing,
                footnotesByID: footnotesByID,
                isCollapsibleHeading: isCollapsible,
                isCollapsed: collapsedHeadingIDs.contains(block.id),
                isFlashed: flashedBlockID == block.id,
                blockAnnotations: blockAnnots,
                searchResults: blockSearch,
                currentSearchResultID: currentFindResultID,
                doubleTapToHighlight: annotationStore.doubleTapSentenceToHighlight,
                isPencilEraserActive: annotationStore.isPencilEraserActive,
                hasPendingRangeStart: multiBlockStart != nil,
                isRangeStartBlock: multiBlockStart?.id == block.id,
                onToggleCollapse: isCollapsible ? { toggleSection(block.id) } : nil,
                onTapPlay: { tapped in
                    isAutoScrollPaused = false
                    playback.playFromBlock(tapped.id)
                },
                onShowOriginalPage: { pageIdx in
                    if hasOriginalPDF {
                        pdfSheetPage = PDFPageSelection(pageIndex: pageIdx)
                    }
                },
                onOpenCrossRef: { targetID in
                    isAutoScrollPaused = true
                    let didExpand = expandSectionsContaining(blockID: targetID, includeSelfIfHeading: true)
                    scrollToBlock(targetID, anchor: .center, proxy: proxy, didExpand: didExpand)
                },
                onAskAboutBlock: { selected in
                    askSeededBlock = selected
                    showingAsk = true
                },
                onTapSentence: { blockID, pos, _ in
                    handleTapSentence(blockID: blockID, position: pos)
                },
                onDoubleTapSentence: { blockID, pos in
                    highlightSentenceAt(blockID: blockID, position: pos)
                },
                onTapExistingAnnotation: { annotID, _ in
                    if let item = paperAnnotations.first(where: { $0.id == annotID }) {
                        if annotationStore.isPencilEraserActive {
                            annotationStore.deleteAnnotation(id: item.id, paper: paper)
                            showToast("Highlight Removed")
                        } else {
                            existingAnnotationPopover = ExistingAnnotationTarget(annotation: item)
                        }
                    }
                },
                onHighlightTextRange: { blockID, startPos, endPos, kind, openNote in
                    let s = BlockTextPosition(blockID: blockID, position: startPos)
                    let e = BlockTextPosition(blockID: blockID, position: endPos)
                    if let anchor = AnnotationAnchor.make(from: s, to: e, in: paper) {
                        let created = createAnnotation(anchor: anchor, kind: kind)
                        if openNote {
                            noteEditorTarget = NoteEditorTarget(annotation: created)
                        } else {
                            showToast(created.isIssue ? "Marked as Issue" : "Highlighted")
                        }
                    }
                },
                onHighlightWholeBlock: { blk, kind, openNote in
                    if let anchor = AnnotationAnchor.makeWholeBlock(blockID: blk.id, in: paper) {
                        let created = createAnnotation(anchor: anchor, kind: kind)
                        if openNote {
                            noteEditorTarget = NoteEditorTarget(annotation: created)
                        } else {
                            showToast(created.isIssue ? "Marked as Issue" : "Highlighted")
                        }
                    }
                },
                onHighlightTableRegion: { blockID, region, kind, openNote in
                    if let anchor = AnnotationAnchor.makeTableRegion(blockID: blockID, region: region, in: paper) {
                        let created = createAnnotation(anchor: anchor, kind: kind)
                        if openNote {
                            noteEditorTarget = NoteEditorTarget(annotation: created)
                        } else {
                            showToast(created.isIssue ? "Marked as Issue" : "Table Highlighted")
                        }
                    }
                },
                onPencilTapSentence: { blockID, pos in
                    handlePencilTapSentence(blockID: blockID, position: pos)
                },
                onPencilStrokeRange: { blockID, startPos, endPos in
                    handlePencilStroke(blockID: blockID, startPos: startPos, endPos: endPos)
                },
                onEditAnnotation: { item in
                    noteEditorTarget = NoteEditorTarget(annotation: item)
                },
                onShowAnnotationMenu: { item in
                    existingAnnotationPopover = ExistingAnnotationTarget(annotation: item)
                },
                onRemoveAnnotation: { item in
                    annotationStore.deleteAnnotation(id: item.id, paper: paper)
                    showToast("Highlight Removed")
                },
                onMarkIssue: { item in
                    annotationStore.markAsIssue(item, paper: paper)
                    showToast("Marked as Issue")
                },
                onStartMultiBlockRange: { blk in
                    multiBlockStart = blk
                    showToast("Tap end block to complete highlight")
                },
                onFinishMultiBlockRange: { endBlk in
                    completeMultiBlockRange(to: endBlk)
                }
            )
            .opacity(isDimmed ? 0.35 : 1.0)
            .id(block.id)

        case .sectionSummary(let id, let headingBlock, let sectionBlocks):
            if let service = summaryService {
                SummaryCardView(
                    title: "In short",
                    summary: service.summary(for: headingBlock.id),
                    isLoading: service.isLoading(key: headingBlock.id),
                    theme: theme,
                    fontSize: effectiveFontSize,
                    lineSpacing: lineSpacing
                )
                .opacity(activeFocusBlockID == nil ? 1.0 : 0.35)
                .onAppear {
                    service.ensureSectionSummary(headingBlock: headingBlock, sectionBlocks: sectionBlocks)
                }
                .id(id)
            }

        case .references(let groupID, let refBlocks):
            let containsActive = activeFocusBlockID.map { id in
                refBlocks.contains(where: { $0.id == id })
            } ?? false
            let isDimmed = activeFocusBlockID != nil && !containsActive

            ReferencesView(
                blocks: refBlocks,
                activeUtterance: activeUtteranceForReader,
                theme: theme,
                fontSize: effectiveFontSize,
                lineSpacing: lineSpacing,
                footnotesByID: footnotesByID,
                highlightSpansByBlockID: referenceHighlightSpans(for: refBlocks),
                flashedBlockID: flashedBlockID,
                onTapBlock: { tapped in
                    isAutoScrollPaused = false
                    playback.playFromBlock(tapped.id)
                },
                onShowOriginalPage: { pageIdx in
                    if hasOriginalPDF {
                        pdfSheetPage = PDFPageSelection(pageIndex: pageIdx)
                    }
                },
                onOpenCrossRef: { targetID in
                    isAutoScrollPaused = true
                    let didExpand = expandSectionsContaining(blockID: targetID, includeSelfIfHeading: true)
                    scrollToBlock(targetID, anchor: .center, proxy: proxy, didExpand: didExpand)
                }
            )
            .opacity(isDimmed ? 0.35 : 1.0)
            .id(groupID)
        }
    }

    // MARK: - Annotation Actions

    private func handleTapSentence(blockID: String, position: TextPosition) {
        if let startBlk = multiBlockStart,
           let endBlk = hierarchy.displayBlocks.first(where: { $0.id == blockID }) {
            let startPos = BlockTextPosition(blockID: startBlk.id, inline: 0, offset: 0)
            let endPos = BlockTextPosition(blockID: endBlk.id, position: position)
            multiBlockStart = nil
            if let sentEnd = SentenceRangeResolver.sentenceAnchor(at: endPos, in: paper),
               let combined = AnnotationAnchor.make(from: startPos, to: sentEnd.end, in: paper) {
                annotationStore.addAnnotation(for: paper, anchor: combined)
                showToast("Multi-Block Highlight Added")
                return
            }
        }

        let pos = BlockTextPosition(blockID: blockID, position: position)
        guard let anchor = SentenceRangeResolver.sentenceAnchor(at: pos, in: paper) else {
            return
        }
        sentencePopoverTarget = SentencePopoverTarget(blockID: blockID, position: position, anchor: anchor)
    }

    private func reimportAndReload(using source: ImportSource) async {
        await libraryStore.reimport(paper: paper, using: source)
        if let updated = libraryStore.papers.first(where: { $0.id == paper.id }) {
            let refreshed = ReaderLayout.analyze(paper: updated)
            hierarchy = refreshed
            collapsedHeadingIDs = Self.loadCollapsedHeadingIDs(for: updated.id, hierarchy: refreshed)
            searchIndex = PaperSearchIndex(paper: updated)
            annotationStore.loadAnnotations(for: updated)
            await playback.load(
                paper: updated,
                libraryStore: libraryStore,
                engineManager: engineManager
            )
        }
    }

    private func highlightSentenceAt(blockID: String, position: TextPosition, kind: AnnotationKind? = nil) {
        let pos = BlockTextPosition(blockID: blockID, position: position)
        guard let anchor = SentenceRangeResolver.sentenceAnchor(at: pos, in: paper) else { return }
        // Double-tapping a sentence that is already highlighted opens its menu (colour, note, remove)
        // instead of stacking a second highlight on top.
        if let existing = paperAnnotations.first(where: { $0.anchor.start == anchor.start && $0.anchor.end == anchor.end }) {
            existingAnnotationPopover = ExistingAnnotationTarget(annotation: existing)
            return
        }
        annotationStore.addAnnotation(for: paper, anchor: anchor, kind: kind)
        showToast("Sentence Highlighted")
    }

    private func handlePencilTapSentence(blockID: String, position: TextPosition) {
        let pos = BlockTextPosition(blockID: blockID, position: position)
        guard let anchor = SentenceRangeResolver.sentenceAnchor(at: pos, in: paper) else { return }
        if annotationStore.isPencilEraserActive {
            eraseAnnotations(overlapping: anchor)
        } else {
            annotationStore.addAnnotation(for: paper, anchor: anchor)
            showToast("Sentence Highlighted")
        }
    }

    private func handlePencilStroke(blockID: String, startPos: TextPosition, endPos: TextPosition) {
        let s = BlockTextPosition(blockID: blockID, position: startPos)
        let e = BlockTextPosition(blockID: blockID, position: endPos)
        guard let anchor = SentenceRangeResolver.sentenceAnchorRange(from: s, to: e, in: paper)
            ?? AnnotationAnchor.make(from: s, to: e, in: paper) else {
            return
        }
        if annotationStore.isPencilEraserActive {
            eraseAnnotations(overlapping: anchor)
        } else {
            annotationStore.addAnnotation(for: paper, anchor: anchor)
            showToast("Highlight Added")
        }
    }

    private func eraseAnnotations(overlapping targetAnchor: AnnotationAnchor) {
        let targetBlocks = Set(targetAnchor.resolvedSegments(in: paper).map(\.blockID))
        var deletedAny = false
        for item in paperAnnotations {
            let itemBlocks = Set(item.anchor.resolvedSegments(in: paper).map(\.blockID))
            if !targetBlocks.isDisjoint(with: itemBlocks) {
                annotationStore.deleteAnnotation(id: item.id, paper: paper)
                deletedAny = true
            }
        }
        if deletedAny {
            showToast("Highlight Erased")
        }
    }

    private func highlightCurrentSpokenSentence() {
        guard let utterance = playback.currentUtterance,
              playback.paper?.id == paper.id else {
            return
        }
        if annotationStore.highlightUtterance(utterance, in: paper) != nil {
            showToast("Highlighted Spoken Sentence")
        }
    }

    private func completeMultiBlockRange(to endBlock: Block) {
        guard let startBlock = multiBlockStart else { return }
        multiBlockStart = nil
        guard let startAnchor = AnnotationAnchor.makeWholeBlock(blockID: startBlock.id, in: paper),
              let endAnchor = AnnotationAnchor.makeWholeBlock(blockID: endBlock.id, in: paper),
              let combined = AnnotationAnchor.make(from: startAnchor.start, to: endAnchor.end, in: paper) else {
            return
        }
        annotationStore.addAnnotation(for: paper, anchor: combined)
        showToast("Multi-Block Highlight Added")
    }

    /// Creates an annotation; the `AnnotationKind.issue` marker from the menus creates an open issue instead.
    private func createAnnotation(anchor: AnnotationAnchor, kind: AnnotationKind?) -> Annotation {
        if kind == .issue {
            return annotationStore.addIssue(for: paper, anchor: anchor)
        }
        return annotationStore.addAnnotation(for: paper, anchor: anchor, kind: kind)
    }

    private func sentenceActionPopover(target: SentencePopoverTarget) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(target.anchor.textQuote.exact)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(maxWidth: 240, alignment: .leading)

            HStack(spacing: 12) {
                ForEach(AnnotationColor.allCases) { color in
                    Button {
                        annotationStore.activeColor = color
                        annotationStore.addAnnotation(for: paper, anchor: target.anchor, kind: .highlight(color))
                        sentencePopoverTarget = nil
                        showToast("Sentence Highlighted")
                    } label: {
                        Circle()
                            .fill(color.swatchColor)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Highlight \(color.displayName)")
                }
            }

            Divider()

            Button {
                annotationStore.addAnnotation(for: paper, anchor: target.anchor)
                sentencePopoverTarget = nil
                showToast("Sentence Highlighted")
            } label: {
                Label("Highlight Sentence", systemImage: "highlighter")
            }

            Button {
                let created = annotationStore.addAnnotation(for: paper, anchor: target.anchor)
                sentencePopoverTarget = nil
                noteEditorTarget = NoteEditorTarget(annotation: created)
            } label: {
                Label("Add Note", systemImage: "square.and.pencil")
            }

            Button {
                annotationStore.addIssue(for: paper, anchor: target.anchor)
                sentencePopoverTarget = nil
                showToast("Marked as Issue")
            } label: {
                Label("Mark as Issue", systemImage: "exclamationmark.bubble")
            }

            Button {
                let created = annotationStore.addIssue(for: paper, anchor: target.anchor)
                sentencePopoverTarget = nil
                noteEditorTarget = NoteEditorTarget(annotation: created)
            } label: {
                Label("Mark as Issue with Note…", systemImage: "exclamationmark.bubble.fill")
            }

            Button {
                sentencePopoverTarget = nil
                isAutoScrollPaused = false
                playback.playFromBlock(target.blockID)
            } label: {
                Label("Play from Here", systemImage: "play.fill")
            }
        }
        .font(.subheadline)
        .padding(14)
    }

    private func multiBlockSelectionBanner(startBlock: Block) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "selection.pin.in.out")
                .foregroundStyle(.tint)
            Text("Tap an ending block or sentence to complete highlight")
                .font(.caption.weight(.medium))
            Spacer()
            Button("Cancel") {
                multiBlockStart = nil
            }
            .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func referenceHighlightSpans(for refBlocks: [Block]) -> [String: [TextHighlightSpan]] {
        var map: [String: [TextHighlightSpan]] = [:]
        let segsMap = segmentsByBlockID
        let searchMap = searchResultsByBlockID
        for block in refBlocks {
            var spans: [TextHighlightSpan] = []
            for entry in segsMap[block.id] ?? [] {
                if case .textRange(_, _, _, let sInl, let sOff, let eInl, let eOff) = entry.segment.coverage {
                    spans.append(TextHighlightSpan(
                        id: entry.annotation.id.uuidString,
                        startInline: sInl,
                        startOffset: sOff,
                        endInline: eInl,
                        endOffset: eOff,
                        source: .forAnnotation(entry.annotation)
                    ))
                }
            }
            for res in searchMap[block.id] ?? [] {
                spans.append(TextHighlightSpan(
                    id: "search-\(res.id)",
                    startInline: res.anchor.start.position.inline,
                    startOffset: res.anchor.start.position.offset,
                    endInline: res.anchor.end.position.inline,
                    endOffset: res.anchor.end.position.offset,
                    source: .searchMatch(isCurrent: res.id == currentFindResultID)
                ))
            }
            if !spans.isEmpty {
                map[block.id] = spans
            }
        }
        return map
    }

    // MARK: - Find in Paper

    private func runFindSearch(proxy: ScrollViewProxy) {
        let trimmed = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            findResults = []
            currentFindIndex = 0
            return
        }
        let idx = searchIndex ?? PaperSearchIndex(paper: paper)
        if searchIndex == nil { searchIndex = idx }
        let results = idx.search(trimmed, options: findOptions)
        findResults = results
        currentFindIndex = 0
        if !results.isEmpty {
            jumpToFindResult(at: 0, proxy: proxy)
        }
    }

    private func jumpToFindResult(at index: Int, proxy: ScrollViewProxy) {
        guard findResults.indices.contains(index) else { return }
        let hit = findResults[index]
        isAutoScrollPaused = true
        let didExpand = expandSectionsContaining(blockID: hit.blockID, includeSelfIfHeading: true)
        scrollToBlock(hit.blockID, anchor: .center, proxy: proxy, didExpand: didExpand)
        flashBlock(hit.blockID)
    }

    private func closeFindBar() {
        withAnimation(.snappy(duration: 0.2)) {
            showingFindBar = false
        }
        clearFindState()
    }

    private func clearFindState() {
        findQuery = ""
        findResults = []
        currentFindIndex = 0
        showFindResultsList = false
    }

    private func dismissTopmostReaderOverlay() -> Bool {
        if noteEditorTarget != nil { noteEditorTarget = nil; return true }
        if existingAnnotationPopover != nil { existingAnnotationPopover = nil; return true }
        if sentencePopoverTarget != nil { sentencePopoverTarget = nil; return true }
        if showingHighlightsSheet { showingHighlightsSheet = false; return true }
        if pdfSheetPage != nil { pdfSheetPage = nil; return true }
        if showingOutline { showingOutline = false; return true }
        if showingAppearance { showingAppearance = false; return true }
        if showingSettings { showingSettings = false; return true }
        if showingPaperInfo { showingPaperInfo = false; return true }
        if showingAsk { showingAsk = false; return true }
        if showingFindBar { closeFindBar(); return true }
        if multiBlockStart != nil { multiBlockStart = nil; return true }
        return false
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.snappy(duration: 0.2)) {
            statusToastMessage = message
        }
        toastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.2)) {
                statusToastMessage = nil
            }
        }
    }

    private var askSheetBinding: Binding<Bool> {
        Binding(
            get: { showingAsk && !usesSidePanel },
            set: { if !$0 { showingAsk = false } }
        )
    }

    private var notesSheetBinding: Binding<Bool> {
        Binding(
            get: { showingHighlightsSheet && !usesSidePanel },
            set: { if !$0 { showingHighlightsSheet = false } }
        )
    }

    /// The contents list hangs from its toolbar button on iPad and Mac. In full screen the toolbar is
    /// hidden and iPhone has no such button, so there it is a sheet.
    private func outlineBinding(asPopover: Bool) -> Binding<Bool> {
        let usesPopover = horizontalSizeClass == .regular && (Self.isMac || !isFullScreen)
        return Binding(
            get: { showingOutline && usesPopover == asPopover },
            set: { if !$0 { showingOutline = false } }
        )
    }

    private func outline(proxy: ScrollViewProxy, isPopover: Bool) -> some View {
        OutlineSheet(entries: outlineEntries, currentEntryID: currentHeadingID, isPopover: isPopover) { entry in
            isAutoScrollPaused = true
            let didExpand = expandSectionsContaining(blockID: entry.id, includeSelfIfHeading: true)
            scrollToBlock(entry.id, anchor: .top, proxy: proxy, didExpand: didExpand)
        }
    }

    private func toggleAsk() {
        askSeededBlock = nil
        withAnimation(.easeInOut(duration: 0.22)) { showingAsk.toggle() }
    }

    private func toggleNotes() {
        withAnimation(.easeInOut(duration: 0.22)) { showingHighlightsSheet.toggle() }
    }

    /// Below this the panel would leave too little of the paper to read.
    private static let sidePanelMinimumWidth: CGFloat = 720

    /// Ask and Notes sit beside the paper where there is room, and are sheets otherwise.
    private var usesSidePanel: Bool {
        horizontalSizeClass == .regular && (hasRoomForSidePanel || onSidePanelNeedsRoom != nil)
    }

    private func closeSidePanel() {
        withAnimation(.easeInOut(duration: 0.22)) {
            showingAsk = false
            showingHighlightsSheet = false
        }
    }

    private func sidePanel(proxy: ScrollViewProxy) -> some View {
        ReaderSidePanel(
            tab: Binding<ReaderSidePanelTab>(
                get: { showingAsk ? .ask : .notes },
                set: { tab in
                    showingAsk = tab == .ask
                    showingHighlightsSheet = tab == .notes
                }
            ),
            qaService: qaService,
            onClose: closeSidePanel,
            ask: { askPanelContent(proxy: proxy, isSidePanel: true) },
            notes: {
                AnnotationsListView(
                    papers: [paper],
                    scopedPaper: paper,
                    annotationStore: annotationStore,
                    isEmbedded: true,
                    onJumpToAnnotation: { _, item in
                        pendingJumpBlockID = item.anchor.start.blockID
                    }
                )
            }
        )
    }

    @ViewBuilder
    private func askPanelContent(proxy: ScrollViewProxy, isSidePanel: Bool) -> some View {
        let activeService = qaService ?? PaperQAService(paper: paper, paperDirectory: paperDirectory)
        AskView(
            qaService: activeService,
            engineManager: engineManager,
            playback: playback,
            seededBlock: $askSeededBlock,
            isSidePanel: isSidePanel,
            onJumpToBlock: { targetBlockID in
                jumpToCitedBlock(targetBlockID, proxy: proxy)
            }
        )
        .onAppear {
            if qaService == nil {
                qaService = activeService
            }
        }
    }

    private func jumpToCitedBlock(_ blockID: String, proxy: ScrollViewProxy) {
        isAutoScrollPaused = true
        let didExpand = expandSectionsContaining(blockID: blockID, includeSelfIfHeading: true)
        scrollToBlock(blockID, anchor: .center, proxy: proxy, didExpand: didExpand)
        flashBlock(blockID)
    }

    private func flashBlock(_ blockID: String) {
        flashTask?.cancel()
        flashedBlockID = blockID
        flashTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            flashedBlockID = nil
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private func runSimulatorQAHooksIfRequested() async {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "openAsk") {
            showingAsk = true
        }
        guard let rawQuestions = defaults.string(forKey: "askQuestions"),
              let service = qaService else {
            return
        }
        if defaults.bool(forKey: "clearQA") {
            service.clearConversation()
        }
        showingAsk = true
        let questions = rawQuestions
            .components(separatedBy: "||")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for q in questions {
            service.ask(question: q)
            while service.isGenerating {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        if defaults.bool(forKey: "jumpFirstCitation"),
           let target = service.messages.last(where: { $0.role == .assistant && !$0.sources.isEmpty })?.sources.first {
            if horizontalSizeClass != .regular {
                showingAsk = false
                try? await Task.sleep(for: .milliseconds(350))
            }
            pendingJumpBlockID = target.primaryBlockID
        }
    }

    private func runSimulatorAnnotationHooksIfRequested() async {
        let defaults = UserDefaults.standard
        // `-readerTheme auto|white|sepia|gray|black` switches the page theme for screenshots.
        if let raw = defaults.string(forKey: "readerTheme"), let chosen = ReaderTheme(rawValue: raw) {
            engineManager.readerPreferences.theme = chosen
        }
        if defaults.bool(forKey: "reimportPDF"), paper.source != .pdfOnDevice, hasOriginalPDF {
            await libraryStore.reimport(paper: paper, using: .pdfOnDevice)
            if let updated = libraryStore.papers.first(where: { $0.id == paper.id }) {
                let refreshed = ReaderLayout.analyze(paper: updated)
                hierarchy = refreshed
                collapsedHeadingIDs = Self.loadCollapsedHeadingIDs(for: updated.id, hierarchy: refreshed)
                searchIndex = PaperSearchIndex(paper: updated)
                annotationStore.loadAnnotations(for: updated)
            }
        }
        if defaults.bool(forKey: "seedVerifyAnnotations") {
            seedVerificationAnnotationsIfNeeded()
        }
        try? await Task.sleep(for: .milliseconds(350))
        if let findText = defaults.string(forKey: "openFind"), !findText.isEmpty {
            showingFindBar = true
            findQuery = findText
            showFindResultsList = true
        }
        if defaults.bool(forKey: "openAppearance") {
            showingAppearance = true
        }
        if defaults.bool(forKey: "openContents") { showingOutline = true }
        if defaults.bool(forKey: "openReaderSettings") { showingSettings = true }
        if defaults.bool(forKey: "sleepAtSectionEnd") {
            playback.sleepAtEndOfSection()
        } else if defaults.integer(forKey: "sleepMinutes") > 0 {
            playback.startSleepTimer(minutes: defaults.integer(forKey: "sleepMinutes"))
        }
        if defaults.bool(forKey: "openHighlights") {
            showingHighlightsSheet = true
        }
        if let jumpID = defaults.string(forKey: "jumpBlockID"), !jumpID.isEmpty {
            pendingJumpBlockID = jumpID
        }
        if defaults.object(forKey: "openPDFPage") != nil {
            let pageIdx = defaults.integer(forKey: "openPDFPage")
            pdfSheetPage = PDFPageSelection(pageIndex: max(0, pageIdx))
        }
    }

    private func seedVerificationAnnotationsIfNeeded() {
        let activePaper = libraryStore.papers.first(where: { $0.id == paper.id }) ?? paper
        guard annotationStore.annotations(for: activePaper.id).isEmpty else { return }
        let ordered = activePaper.inReadingOrder()

        // 1. Highlight a sentence containing inline math (or first body sentence for PDF papers)
        if let mathBlock = ordered.blocks.first(where: { block in
            guard case .paragraph(let inlines) = block.kind else { return false }
            return inlines.contains { if case .math = $0 { return true }; return false }
        }) {
            let mathIdx: Int = {
                if case .paragraph(let inlines) = mathBlock.kind {
                    return inlines.firstIndex { if case .math = $0 { return true }; return false } ?? 0
                }
                return 0
            }()
            let pos = BlockTextPosition(blockID: mathBlock.id, inline: mathIdx, offset: 0)
            if let anchor = SentenceRangeResolver.sentenceAnchor(at: pos, in: ordered) {
                annotationStore.addAnnotation(
                    for: ordered,
                    anchor: anchor,
                    kind: .highlight(.yellow),
                    note: "Inline math sentence verified"
                )
            }
        } else if let bodyBlock = ordered.blocks.first(where: { block in
            guard block.role == .body, case .paragraph(let inlines) = block.kind else { return false }
            return inlines.displayText.count > 40
        }) {
            let pos = BlockTextPosition(blockID: bodyBlock.id, inline: 0, offset: 0)
            if let anchor = SentenceRangeResolver.sentenceAnchor(at: pos, in: ordered) {
                annotationStore.addAnnotation(
                    for: ordered,
                    anchor: anchor,
                    kind: .highlight(.yellow),
                    note: "Two-column PDF sentence highlight"
                )
            }
        }

        // 2. Highlight first display equation atomically
        if let eqBlock = ordered.blocks.first(where: {
            if case .equation = $0.kind { return true }
            return false
        }), let eqAnchor = AnnotationAnchor.makeWholeBlock(blockID: eqBlock.id, in: ordered) {
            annotationStore.addAnnotation(
                for: ordered,
                anchor: eqAnchor,
                kind: .highlight(.blue),
                note: "Key loss formulation"
            )
        }

        // 3. Highlight a Table row + cell if table exists
        if let tblBlock = ordered.blocks.first(where: {
            if case .table(let t) = $0.kind { return t.rows.count > 2 }
            return false
        }), case .table(let table) = tblBlock.kind {
            let colCount = TableGrid(table: table).columnCount
            if let rowAnchor = AnnotationAnchor.makeTableRegion(
                blockID: tblBlock.id,
                region: .row(min(2, table.rows.count - 1), columnCount: max(1, colCount)),
                in: ordered
            ) {
                annotationStore.addAnnotation(
                    for: ordered,
                    anchor: rowAnchor,
                    kind: .highlight(.green),
                    note: "Table row highlight"
                )
            }
        }
    }
    #endif

    private var activeUtteranceForReader: Utterance? {
        guard playback.paper?.id == paper.id else { return nil }
        return playback.currentUtterance
    }

    private var currentBlockPageIndex: Int? {
        guard let blockID = playback.currentBlockID else { return nil }
        return paper.blocks.first(where: { $0.id == blockID })?.pageIndex
    }

    // MARK: - Section Collapse State

    private static func collapsedStorageKey(for paperID: UUID) -> String {
        "papervoice.collapsedSections.\(paperID.uuidString)"
    }

    private static func loadCollapsedHeadingIDs(
        for paperID: UUID,
        hierarchy: ReaderLayout.Hierarchy
    ) -> Set<String> {
        let key = collapsedStorageKey(for: paperID)
        if let stored = UserDefaults.standard.array(forKey: key) as? [String] {
            return Set(stored).intersection(Set(hierarchy.collapsibleHeadingIDs))
        }
        return hierarchy.defaultCollapsedHeadingIDs
    }

    private func persistCollapsedSections() {
        let key = Self.collapsedStorageKey(for: paper.id)
        UserDefaults.standard.set(Array(collapsedHeadingIDs).sorted(), forKey: key)
    }

    private func toggleSection(_ headingID: String) {
        withAnimation(.easeInOut(duration: 0.22)) {
            if collapsedHeadingIDs.contains(headingID) {
                collapsedHeadingIDs.remove(headingID)
            } else {
                collapsedHeadingIDs.insert(headingID)
            }
        }
        persistCollapsedSections()
    }

    private func collapseAllSections() {
        withAnimation(.easeInOut(duration: 0.22)) {
            collapsedHeadingIDs = Set(hierarchy.collapsibleHeadingIDs)
        }
        persistCollapsedSections()
    }

    private func expandAllSections() {
        withAnimation(.easeInOut(duration: 0.22)) {
            collapsedHeadingIDs.removeAll()
        }
        persistCollapsedSections()
    }

    @discardableResult
    private func expandSectionsContaining(blockID: String, includeSelfIfHeading: Bool) -> Bool {
        var toExpand = hierarchy.parentHeadingIDsByBlockID[blockID] ?? []
        if includeSelfIfHeading && collapsibleHeadingSet.contains(blockID) {
            toExpand.append(blockID)
        }
        let needed = toExpand.filter { collapsedHeadingIDs.contains($0) }
        guard !needed.isEmpty else { return false }

        withAnimation(.easeInOut(duration: 0.22)) {
            for id in needed {
                collapsedHeadingIDs.remove(id)
            }
        }
        persistCollapsedSections()
        return true
    }

    private func scrollToBlock(
        _ targetID: String,
        anchor: UnitPoint,
        proxy: ScrollViewProxy,
        didExpand: Bool
    ) {
        scrollTask?.cancel()
        scrollTask = Task { @MainActor in
            if didExpand {
                try? await Task.sleep(for: .milliseconds(80))
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(targetID, anchor: anchor)
            }
            // Second pass helps LazyVStack settle accurately on distant blocks (tables/equations).
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                proxy.scrollTo(targetID, anchor: anchor)
            }
        }
    }

    // MARK: - Subviews

    private var paperHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let arxivID = paper.arxivID, !arxivID.isEmpty {
                    Text("arXiv:\(arxivID)")
                        .font(.caption.monospaced().weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(theme.secondaryBackgroundColor))
                        .foregroundStyle(theme.mutedTextColor)
                }

                Text(sourceLabel)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(theme.secondaryBackgroundColor))
                    .foregroundStyle(theme.mutedTextColor)

                Spacer()

                if hasOriginalPDF {
                    Button {
                        pdfSheetPage = PDFPageSelection(pageIndex: currentBlockPageIndex ?? 0)
                    } label: {
                        Label("PDF", systemImage: "doc.richtext")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            nonHyphenatedTitleText(paper.title)
                .font(.system(size: effectiveFontSize * 1.38, weight: .bold, design: .serif))
                .foregroundStyle(theme.textColor)
                .fixedSize(horizontal: false, vertical: true)

            if !paper.authors.isEmpty {
                Text(paper.authors.joined(separator: ", "))
                    .font(.system(size: max(14, effectiveFontSize * 0.86), design: .serif))
                    .foregroundStyle(theme.mutedTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let date = paper.documentDate {
                Text(date.accessibilityText)
                    .font(.system(size: max(13, effectiveFontSize * 0.78), design: .serif))
                    .foregroundStyle(theme.mutedTextColor)
                    .accessibilityLabel(date.labelledText)
            }
        }
    }

    private func nonHyphenatedTitleText(_ string: String) -> Text {
        var attr = AttributedString(string)
        let style = NSMutableParagraphStyle()
        style.hyphenationFactor = 0
        attr.uiKit.paragraphStyle = style
        return Text(attr)
    }

    private var fallbackBanner: some View {
        let choice: VoiceEngineChoice = engineManager.selectedEngineChoice == .pocket ? .pocket : .kokoro
        let engineState = engineManager.state(for: choice)
        // Pocket falls back to Kokoro when Kokoro is installed, otherwise to the Apple voice.
        let fallbackLabel: String = {
            if choice == .pocket, case .ready = engineManager.kokoroState {
                return "Kokoro voice"
            }
            return engineManager.appleFallbackVoiceLabel
        }()
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: "waveform.badge.exclamationmark")
                .font(.title3)
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 4) {
                switch engineState {
                case .notInstalled:
                    Text("Using \(fallbackLabel)")
                        .font(.subheadline.weight(.semibold))
                    Text("Download the \(choice.shortName) voice for natural offline reading.")
                        .font(.caption)
                        .foregroundStyle(theme.mutedTextColor)
                case .downloading(let progress):
                    Text("Downloading the \(choice.shortName) voice… \(Int(progress * 100))%")
                        .font(.subheadline.weight(.semibold))
                    ProgressView(value: progress)
                case .unavailable(let reason):
                    Text("Using \(fallbackLabel)")
                        .font(.subheadline.weight(.semibold))
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(theme.mutedTextColor)
                case .ready:
                    EmptyView()
                }

                if let err = engineManager.downloadError {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }

            Spacer()

            if case .notInstalled = engineState {
                Button("Download") {
                    Task { await engineManager.downloadModel(for: choice) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            Button {
                fallbackBannerDismissed = true
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.mutedTextColor)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss voice banner")
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(theme.secondaryBackgroundColor)
        )
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.caption)
                .foregroundStyle(theme.textColor)
            Spacer()
            Button("Dismiss") {
                playback.playbackError = nil
            }
            .font(.caption.weight(.semibold))
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.red.opacity(0.12))
        )
    }
}

private enum ReaderContentMode: String, CaseIterable, Identifiable {
    case reader = "Reader"
    case pdf = "PDF"
    var id: String { rawValue }
}

private struct PDFPageSelection: Identifiable {
    let id = UUID()
    let pageIndex: Int
}

private struct PencilInteractionBridgeView: UIViewRepresentable {
    let onToggleHighlighterEraser: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onToggleHighlighterEraser: onToggleHighlighterEraser)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        let interaction = UIPencilInteraction()
        interaction.delegate = context.coordinator
        view.addInteraction(interaction)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onToggleHighlighterEraser = onToggleHighlighterEraser
    }

    @MainActor
    final class Coordinator: NSObject, UIPencilInteractionDelegate {
        var onToggleHighlighterEraser: () -> Void

        init(onToggleHighlighterEraser: @escaping () -> Void) {
            self.onToggleHighlighterEraser = onToggleHighlighterEraser
        }

        func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
            onToggleHighlighterEraser()
        }

        @available(iOS 17.5, *)
        func pencilInteraction(
            _ interaction: UIPencilInteraction,
            didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze
        ) {
            if squeeze.phase == .ended {
                onToggleHighlighterEraser()
            }
        }
    }
}

private struct ReaderAppearancePopover: View {
    @Binding var preferences: ReaderPreferences
    @Bindable var annotationStore: AnnotationStore
    let isSummaryModelAvailable: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Appearance")
                    .font(.headline)

                ReaderThemePicker(selection: $preferences.theme, dimLight: $preferences.dimLight)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Font Size")
                        Spacer()
                        Text("\(Int(preferences.fontSize)) pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline)

                    Slider(value: $preferences.fontSize, in: 14 ... 28, step: 1)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Line Spacing")
                        Spacer()
                        Text("\(Int(preferences.lineSpacing)) pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline)

                    Slider(value: $preferences.lineSpacing, in: 2 ... 14, step: 1)
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Dim Other Paragraphs", isOn: $preferences.focusMode)
                        .font(.subheadline)

                    Text("While listening, fade everything except the paragraph being read")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, -6)

                    Toggle("Show Summaries", isOn: $preferences.showSummaries)
                        .font(.subheadline)
                        .disabled(!isSummaryModelAvailable)

                    if !isSummaryModelAvailable {
                        Text("Requires Apple Intelligence on supported devices")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, -6)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Text("Annotations")
                        .font(.headline)

                    Picker("Highlight Color", selection: $annotationStore.activeColor) {
                        ForEach(AnnotationColor.allCases) { color in
                            Text(color.displayName).tag(color)
                        }
                    }
                    .pickerStyle(.menu)
                    .font(.subheadline)

                    Toggle("Underline Style", isOn: $annotationStore.activeStyleIsUnderline)
                        .font(.subheadline)

                    Toggle("Double-Tap Sentence to Highlight", isOn: $annotationStore.doubleTapSentenceToHighlight)
                        .font(.subheadline)

                    Button {
                        annotationStore.togglePencilHighlighterOrEraser()
                    } label: {
                        Label(
                            annotationStore.isPencilEraserActive ? "Pencil Mode: Eraser" : "Pencil Mode: Highlighter",
                            systemImage: annotationStore.isPencilEraserActive ? "eraser" : "pencil.tip"
                        )
                        .font(.subheadline)
                    }
                }
            }
            .padding()
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 280)
    }
}

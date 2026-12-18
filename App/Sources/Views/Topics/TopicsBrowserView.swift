import PaperModel
import SwiftUI

/// A node of the topic tree, as a navigation value.
struct TopicRoute: Hashable {
    let path: [String]
}

private extension CoverService {
    /// Topic screens share one cover cache. Covers are also cached on disk, so this stays cheap.
    static let topicBrowser = CoverService()
}

/// Browse the library by topic, one level at a time: fields, then subtopics, then the items.
/// Counts roll up, so a field counts every item below it once. Works as the whole iPhone screen
/// (`rootPath` empty) or as the iPad detail for a sidebar node (`rootPath` = that node).
struct TopicsBrowserView: View {
    @Bindable var libraryStore: LibraryStore
    var rootPath: [String] = []
    var onOpenPaper: (Paper) -> Void

    var body: some View {
        NavigationStack {
            TopicNodeView(libraryStore: libraryStore, path: rootPath, route: TopicRoute.init, onOpenPaper: onOpenPaper)
                .navigationDestination(for: TopicRoute.self) { route in
                    TopicNodeView(libraryStore: libraryStore, path: route.path, route: TopicRoute.init, onOpenPaper: onOpenPaper)
                }
        }
    }
}

/// One level of the topic tree. An empty `path` is the top level.
/// `Route` is the navigation value a subtopic row pushes, so the view can live in a stack whose
/// path is typed for a different screen (the iPad library stack also pushes the reader).
struct TopicNodeView<Route: Hashable>: View {
    @Bindable var libraryStore: LibraryStore
    let path: [String]
    let route: ([String]) -> Route
    var onOpenPaper: (Paper) -> Void

    @State private var editingPaper: Paper?
    @State private var managingNode = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var tree: [TopicNode] { libraryStore.topicTree }
    private var node: TopicNode? { path.isEmpty ? nil : TopicIndex.node(at: path, in: tree) }
    private var children: [TopicNode] { path.isEmpty ? tree : (node?.children ?? []) }

    /// Items to show as covers: those filed directly on this node, or everything below a leaf.
    private var items: [Paper] {
        guard let node else { return [] }
        let ids = Set(node.children.isEmpty ? node.paperIDs : node.directIDs)
        return libraryStore.papers.filter { ids.contains($0.id) }
    }

    private var title: String { path.last ?? "Topics" }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if path.isEmpty && tree.isEmpty {
                    emptyState
                }
                if !children.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(children.enumerated()), id: \.element.id) { index, child in
                            NavigationLink(value: route(child.path)) {
                                TopicRow(libraryStore: libraryStore, node: child)
                            }
                            .buttonStyle(.plain)
                            if index < children.count - 1 { Divider().padding(.leading, 76) }
                        }
                    }
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                if !items.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        if !children.isEmpty {
                            Text("Also in \(title)")
                                .font(.headline)
                                .accessibilityAddTraits(.isHeader)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130, maximum: 190), spacing: 16, alignment: .top)], spacing: 18) {
                            ForEach(items) { paper in
                                TopicItemCard(libraryStore: libraryStore, paper: paper)
                                    .onTapGesture { onOpenPaper(paper) }
                                    .contextMenu {
                                        Button("Edit Topics\u{2026}", systemImage: "square.stack.3d.up") { editingPaper = paper }
                                    }
                                    .accessibilityElement(children: .combine)
                                    .accessibilityAddTraits(.isButton)
                                    .accessibilityAction(named: "Edit Topics") { editingPaper = paper }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(path.isEmpty ? .large : .inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    TopicResortButton(libraryStore: libraryStore)
                    if node != nil {
                        Button("Rename or Merge\u{2026}", systemImage: "pencil") { managingNode = true }
                    }
                } label: {
                    Label("Topic Options", systemImage: "ellipsis.circle")
                }
            }
        }
        .sheet(item: $editingPaper) { paper in
            TopicEditorSheet(libraryStore: libraryStore, paper: paper)
                .macSheetFrame(minWidth: 480, minHeight: 440, idealWidth: 520, idealHeight: 520)
        }
        .sheet(isPresented: $managingNode) {
            if let node {
                TopicNodeEditorSheet(libraryStore: libraryStore, node: node)
                    .macSheetFrame(minWidth: 460, minHeight: 360)
            }
        }
        .overlay(alignment: .bottom) { TopicProgressPill(service: libraryStore.topicService) }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Topics Yet", systemImage: "square.stack.3d.up")
        } description: {
            Text("PaperVoice files each paper and book under a topic on its own. Topics appear here as soon as the first one is sorted.")
        } actions: {
            Button("Sort My Library") { libraryStore.topicService.backfillMissing() }
        }
    }
}

private struct TopicRow: View {
    let libraryStore: LibraryStore
    let node: TopicNode

    private var firstPaper: Paper? {
        guard let id = node.paperIDs.first else { return nil }
        return libraryStore.papers.first { $0.id == id }
    }

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let paper = firstPaper {
                    TopicThumbnail(libraryStore: libraryStore, paper: paper)
                } else {
                    Color.clear
                }
            }
            .frame(width: 44, height: 56)

            VStack(alignment: .leading, spacing: 2) {
                Text(node.name).font(.headline).lineLimit(2)
                if !node.children.isEmpty {
                    Text(node.children.prefix(3).map(\.name).joined(separator: ", "))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Text("\(node.count)")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 64)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(node.name), \(node.count) \(node.count == 1 ? "item" : "items")")
        .accessibilityHint(node.children.isEmpty ? "Shows the items" : "Shows \(node.children.count) subtopics")
    }
}

private struct TopicThumbnail: View {
    let libraryStore: LibraryStore
    let paper: Paper

    var body: some View {
        let entry = CoverService.topicBrowser.entry(for: paper.id)
        PaperCoverArtView(paper: paper, entry: entry, cornerRadius: 5, isPlaying: false, showShadow: false, fixedAspect: true)
            .task(id: paper.id) {
                await CoverService.topicBrowser.ensureLoaded(
                    for: paper, paperDirectory: libraryStore.paperDirectory(for: paper.id)
                )
            }
    }
}

/// Read-only card: cover, title, topic chips. Opening and editing are handled by the parent.
private struct TopicItemCard: View {
    let libraryStore: LibraryStore
    let paper: Paper

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TopicThumbnail(libraryStore: libraryStore, paper: paper)
            Text(paper.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
            TopicChipsView(topics: paper.topics, limit: 1)
        }
    }
}

/// Starts a full re-sort and says what it will and will not touch.
struct TopicResortButton: View {
    let libraryStore: LibraryStore

    var body: some View {
        Button("Re-sort Topics", systemImage: "arrow.triangle.2.circlepath") {
            libraryStore.topicService.resortAll()
        }
        .disabled(libraryStore.topicService.isWorking)
    }
}

/// Floating "Sorting topics 3 of 13" status. Shows only while a run is active.
struct TopicProgressPill: View {
    let service: TopicService

    var body: some View {
        if service.isWorking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(service.progress.map { "Sorting topics \($0.done) of \($0.total)" } ?? "Splitting large topics")
                    .font(.footnote.weight(.medium))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
            .padding(.bottom, 12)
            .accessibilityElement(children: .combine)
            .transition(.opacity)
        }
    }
}

import PaperModel
import SwiftUI

struct LibrarySidebarView: View {
    @Bindable var libraryStore: LibraryStore
    @Binding var selection: SidebarDestination?
    @Binding var showingSettings: Bool
    @Binding var showingNewCollectionAlert: Bool
    let onRenameCollection: (PaperCollection) -> Void

    @State private var isSidebarFileDropTargeted = false
    @State private var targetedCollectionID: UUID?

    var body: some View {
        List(selection: $selection) {
            Section("Library") {
                ForEach(librarySections) { item in
                    NavigationLink(value: item) {
                        Label(item.title, systemImage: item.systemImage)
                    }
                    .badge(count(for: item))
                    .hoverEffect(.highlight)
                }
            }

            Section {
                if libraryStore.collections.isEmpty {
                    Button {
                        showingNewCollectionAlert = true
                    } label: {
                        Label("New Collection…", systemImage: "plus.circle")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .hoverEffect(.highlight)
                } else {
                    ForEach(libraryStore.collections) { col in
                        let destination = SidebarDestination.collection(col.id)
                        NavigationLink(value: destination) {
                            Label(col.name, systemImage: "folder")
                        }
                        .badge(col.paperIDs.count)
                        .hoverEffect(.highlight)
                        .listRowBackground(
                            targetedCollectionID == col.id
                                ? RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.18))
                                : nil
                        )
                        .onDrop(
                            of: PaperDropHandler.acceptedCollectionDropTypes,
                            isTargeted: Binding(
                                get: { targetedCollectionID == col.id },
                                set: { isTargeted in
                                    if isTargeted {
                                        targetedCollectionID = col.id
                                    } else if targetedCollectionID == col.id {
                                        targetedCollectionID = nil
                                    }
                                }
                            )
                        ) { providers in
                            PaperDropHandler.handleCollectionDrop(
                                providers: providers,
                                into: col.id,
                                libraryStore: libraryStore
                            )
                        }
                        .contextMenu {
                            Button("Rename", systemImage: "pencil") {
                                onRenameCollection(col)
                            }
                            Button("Delete Collection", systemImage: "trash", role: .destructive) {
                                if selection == .collection(col.id) {
                                    selection = .all
                                }
                                libraryStore.deleteCollection(col.id)
                            }
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Collections")
                    Spacer()
                    // With no collections the "New Collection…" row is the one way in; the header
                    // button only appears once there are rows, so the action never shows twice.
                    if !libraryStore.collections.isEmpty {
                        Button {
                            showingNewCollectionAlert = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.subheadline.weight(.semibold))
                                .frame(minWidth: 44, minHeight: 32, alignment: .trailing)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("New Collection")
                        .hoverEffect(.highlight)
                    }
                }
            }

            TopicSidebarSection(libraryStore: libraryStore) { SidebarDestination.topic($0) }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) { TopicProgressPill(service: libraryStore.topicService) }
        #if targetEnvironment(macCatalyst)
        .navigationTitle("")
        #else
        .navigationTitle("PaperVoice")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .accessibilityLabel("Settings")
            }
        }
        #endif
        .onDrop(of: PaperDropHandler.acceptedFileTypes, isTargeted: $isSidebarFileDropTargeted) { providers in
            PaperDropHandler.handleFileDrop(providers: providers, libraryStore: libraryStore)
        }
        .overlay {
            if isSidebarFileDropTargeted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.accentColor.opacity(0.08))
                    )
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Recently Deleted appears only while it holds something, or while it is the screen being shown.
    private var librarySections: [SidebarDestination] {
        let showsDeleted = !libraryStore.recentlyDeleted.isEmpty || selection == .recentlyDeleted
        return SidebarDestination.librarySections + (showsDeleted ? [.recentlyDeleted] : [])
    }

    private func count(for destination: SidebarDestination) -> Int {
        switch destination {
        case .continueReading:
            libraryStore.papers.filter { paper in
                guard libraryStore.progress(for: paper.id) != nil else { return false }
                return libraryStore.progressFraction(for: paper) < 0.98
            }.count
        case .all:
            libraryStore.papers.count
        case .papers:
            libraryStore.papers.filter { $0.shelf == .paper }.count
        case .books:
            libraryStore.papers.filter { $0.shelf == .book }.count
        case .finished:
            libraryStore.papers.filter { libraryStore.progressFraction(for: $0) >= 0.98 }.count
        case .collection(let id):
            libraryStore.collections.first(where: { $0.id == id })?.paperIDs.count ?? 0
        case .recentlyDeleted:
            libraryStore.recentlyDeleted.count
        case .highlightsAndNotes, .topic:
            0
        }
    }
}

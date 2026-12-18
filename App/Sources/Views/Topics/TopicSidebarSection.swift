import PaperModel
import SwiftUI

/// iPad sidebar section "Topics": one row per field, counts rolled up.
/// `destination` maps a node path to the sidebar's own selection value (a new case on SidebarDestination).
struct TopicSidebarSection<Destination: Hashable>: View {
    let libraryStore: LibraryStore
    let destination: ([String]) -> Destination

    var body: some View {
        let tree = libraryStore.topicTree
        Section("Topics") {
            if tree.isEmpty {
                Label("Sorting\u{2026}", systemImage: "square.stack.3d.up")
                    .foregroundStyle(.secondary)
            } else {
                // Top-level fields only, as plain rows like the Library rows above; the topic
                // browser in the main column lists each field's subtopics.
                ForEach(tree) { node in link(node) }
            }
        }
    }

    private func link(_ node: TopicNode) -> some View {
        NavigationLink(value: destination(node.path)) {
            Label(node.name, systemImage: node.depth == 1 ? "square.stack.3d.up" : "square.stack")
        }
        .badge(node.count)
        .hoverEffect(.highlight)
    }
}

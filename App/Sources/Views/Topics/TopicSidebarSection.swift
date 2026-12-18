import PaperModel
import SwiftUI

/// iPad sidebar section "Topics": fields as disclosure groups, subtopics below, counts rolled up.
/// `destination` maps a node path to the sidebar's own selection value (a new case on SidebarDestination).
struct TopicSidebarSection<Destination: Hashable>: View {
    let libraryStore: LibraryStore
    let destination: ([String]) -> Destination

    @State private var expanded: Set<String> = []

    var body: some View {
        let tree = libraryStore.topicTree
        Section("Topics") {
            if tree.isEmpty {
                Label("Sorting\u{2026}", systemImage: "square.stack.3d.up")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(tree) { node in row(node) }
            }
        }
    }

    private func row(_ node: TopicNode) -> AnyView {
        if node.children.isEmpty {
            return AnyView(link(node))
        }
        return AnyView(
            DisclosureGroup(isExpanded: Binding(
                get: { expanded.contains(node.id) },
                set: { if $0 { expanded.insert(node.id) } else { expanded.remove(node.id) } }
            )) {
                ForEach(node.children) { child in row(child) }
            } label: {
                link(node)
            }
        )
    }

    private func link(_ node: TopicNode) -> some View {
        NavigationLink(value: destination(node.path)) {
            Label(node.name, systemImage: node.depth == 1 ? "square.stack.3d.up" : "square.stack")
        }
        .badge(node.count)
        .hoverEffect(.highlight)
    }
}

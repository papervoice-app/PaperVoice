import PaperModel
import SwiftUI

/// Papers deleted in the last 30 days, with their highlights and notes intact.
struct RecentlyDeletedView: View {
    @Bindable var libraryStore: LibraryStore

    @State private var pendingRemoval: [DeletedPaper] = []

    var body: some View {
        Group {
            if libraryStore.recentlyDeleted.isEmpty {
                ContentUnavailableView(
                    "No Recently Deleted Papers",
                    systemImage: "trash",
                    description: Text("Papers you delete stay here for \(DeletedPaperArchive.retentionDays) days.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemGroupedBackground))
            } else {
                List {
                    Section {
                        ForEach(libraryStore.recentlyDeleted) { paper in
                            row(paper)
                        }
                    } footer: {
                        Text("Highlights and notes come back with a restored paper. Deleted papers stay on this device only and are removed after \(DeletedPaperArchive.retentionDays) days.")
                    }
                }
                .listStyle(.insetGrouped)
                .macListLayout()
            }
        }
        .navigationTitle("Recently Deleted")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !libraryStore.recentlyDeleted.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Delete All", role: .destructive) {
                        pendingRemoval = libraryStore.recentlyDeleted
                    }
                }
            }
        }
        .alert(removalTitle, isPresented: isConfirmingRemoval) {
            Button("Delete", role: .destructive) {
                libraryStore.deletePermanently(pendingRemoval)
                pendingRemoval = []
            }
            Button("Cancel", role: .cancel) { pendingRemoval = [] }
        } message: {
            Text("Highlights and notes are deleted too. This can't be undone.")
        }
        .alert("Error", isPresented: Binding(
            get: { libraryStore.lastError != nil },
            set: { if !$0 { libraryStore.lastError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(libraryStore.lastError ?? "")
        }
    }

    private func row(_ paper: DeletedPaper) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(paper.title)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                Text(detail(for: paper))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("Restore") { libraryStore.restore(paper) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Restore \(paper.title)")
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Delete", systemImage: "trash", role: .destructive) { pendingRemoval = [paper] }
        }
        .contextMenu {
            Button("Restore", systemImage: "arrow.uturn.backward") { libraryStore.restore(paper) }
            Button("Delete Now…", systemImage: "trash", role: .destructive) { pendingRemoval = [paper] }
        }
    }

    private func detail(for paper: DeletedPaper) -> String {
        let days = paper.daysLeft()
        let left = days == 1 ? "1 day left" : "\(days) days left"
        guard let author = paper.authors.first else { return left }
        return "\(left) · \(author)\(paper.authors.count > 1 ? " et al." : "")"
    }

    private var removalTitle: String {
        if pendingRemoval.count == 1, let paper = pendingRemoval.first {
            return "Permanently Delete “\(paper.title)”?"
        }
        return "Permanently Delete \(pendingRemoval.count) Papers?"
    }

    private var isConfirmingRemoval: Binding<Bool> {
        Binding(get: { !pendingRemoval.isEmpty }, set: { if !$0 { pendingRemoval = [] } })
    }
}

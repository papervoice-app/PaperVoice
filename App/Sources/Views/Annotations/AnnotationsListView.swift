import Annotations
import PaperModel
import PencilKit
import SwiftUI
import UIKit

enum AnnotationFilterScope: String, CaseIterable, Identifiable {
    case all = "All"
    case withNotes = "Notes"
    case sketches = "Sketches"
    case underlines = "Underlines"
    case issues = "Issues"

    var id: String { rawValue }
}

/// "Notes" view: works either scoped to a single paper or across the entire library.
struct AnnotationsListView: View {
    let papers: [Paper]
    let scopedPaper: Paper?
    @Bindable var annotationStore: AnnotationStore
    /// Inside the reader's side panel there is no navigation bar, so search and export sit in the list's own header.
    var isEmbedded = false
    let onJumpToAnnotation: (Paper, Annotation) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale

    @State private var searchQuery: String = ""
    @State private var selectedColorFilter: AnnotationColor? = nil
    @State private var selectedPaperFilterID: UUID? = nil
    @State private var filterScope: AnnotationFilterScope = .all
    @State private var editingTarget: EditingItem?
    @State private var copiedConfirmation = false
    @State private var copiedChecklistConfirmation = false
    @State private var issueStatusFilter: IssueStatus? = .open

    /// Paper the checklist action applies to: the scoped paper, or the one picked in the library-wide filter.
    private var checklistPaper: Paper? {
        scopedPaper ?? selectedPaperFilterID.flatMap { papersByID[$0] }
    }

    private var openIssueCount: Int {
        baseAnnotations.filter { pair in
            pair.annotation.isOpenIssue && (selectedPaperFilterID == nil || pair.paper.id == selectedPaperFilterID)
        }.count
    }

    private struct EditingItem: Identifiable {
        let id = UUID()
        let paper: Paper
        let annotation: Annotation
    }

    private var papersByID: [UUID: Paper] {
        Dictionary(uniqueKeysWithValues: papers.map { ($0.id, $0) })
    }

    private var baseAnnotations: [(paper: Paper, annotation: Annotation)] {
        if let scopedPaper {
            return annotationStore.annotations(for: scopedPaper.id).map { (scopedPaper, $0) }
        }
        return papers.flatMap { paper in
            annotationStore.annotations(for: paper.id).map { (paper, $0) }
        }
    }

    private var filteredEntries: [(paper: Paper, annotation: Annotation)] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return baseAnnotations.filter { pair in
            let item = pair.annotation

            if let selectedPaperFilterID, pair.paper.id != selectedPaperFilterID {
                return false
            }
            if let selectedColorFilter, item.kind.color != selectedColorFilter {
                return false
            }
            switch filterScope {
            case .all:
                break
            case .withNotes:
                let hasText = !(item.note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                if !hasText { return false }
            case .sketches:
                if item.drawingData?.isEmpty != false { return false }
            case .underlines:
                if !item.kind.isUnderline { return false }
            case .issues:
                guard let issue = item.issue else { return false }
                if let issueStatusFilter, issue.status != issueStatusFilter { return false }
            }

            if !query.isEmpty {
                let haystack = [
                    item.anchor.textQuote.exact,
                    item.note ?? "",
                    item.tags.joined(separator: " "),
                    item.anchor.sectionHint ?? "",
                    pair.paper.title
                ].joined(separator: " ").lowercased()
                if !haystack.contains(query) {
                    return false
                }
            }
            return true
        }
        .sorted { $0.annotation.updatedAt > $1.annotation.updatedAt }
    }

    private var emptyTitle: String {
        if baseAnnotations.isEmpty { return "No Highlights Yet" }
        if filterScope == .issues && baseAnnotations.allSatisfy({ !$0.annotation.isIssue }) { return "No Issues" }
        return "No Matching Annotations"
    }

    private var emptyDescription: String {
        if baseAnnotations.isEmpty {
            return "Tap any sentence, formula, or table cell while reading to highlight it or add a note."
        }
        if filterScope == .issues {
            return "While reading, tap a sentence and choose Mark as Issue to flag something to fix in your draft."
        }
        return "Try clearing your search or color filter."
    }

    private var markdownToExport: String {
        if let scopedPaper {
            let items = filteredEntries.map(\.annotation)
            return MarkdownExporter.export(paper: scopedPaper, annotations: items)
        }
        if let selectedPaperFilterID, let targetPaper = papersByID[selectedPaperFilterID] {
            let items = filteredEntries.map(\.annotation)
            return MarkdownExporter.export(paper: targetPaper, annotations: items)
        }
        let grouped = Dictionary(grouping: filteredEntries, by: \.paper.id)
        return papers.compactMap { paper in
            guard let items = grouped[paper.id], !items.isEmpty else { return nil }
            return MarkdownExporter.export(paper: paper, annotations: items.map(\.annotation))
        }.joined(separator: "\n---\n\n")
    }

    var body: some View {
        let entries = filteredEntries
        return VStack(spacing: 0) {
            if isEmbedded { embeddedSearchBar }
            filterHeader

            if entries.isEmpty {
                ContentUnavailableView(
                    emptyTitle,
                    systemImage: filterScope == .issues ? "exclamationmark.bubble" : "note.text",
                    description: Text(emptyDescription)
                )
            } else {
                List {
                    ForEach(entries, id: \.annotation.id) { entry in
                        annotationRow(paper: entry.paper, annotation: entry.annotation)
                            .macRowPadding(4)
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                if let issue = entry.annotation.issue {
                                    Button {
                                        annotationStore.setIssueStatus(
                                            id: entry.annotation.id,
                                            status: issue.status == .open ? .resolved : .open,
                                            paper: entry.paper
                                        )
                                    } label: {
                                        Label(
                                            issue.status == .open ? "Resolve" : "Reopen",
                                            systemImage: issue.status == .open ? "checkmark.circle" : "arrow.uturn.backward.circle"
                                        )
                                    }
                                    .tint(issue.status == .open ? .green : .orange)
                                } else {
                                    Button {
                                        annotationStore.markAsIssue(entry.annotation, paper: entry.paper)
                                    } label: {
                                        Label("Issue", systemImage: "exclamationmark.bubble")
                                    }
                                    .tint(.red)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    annotationStore.deleteAnnotation(id: entry.annotation.id, paper: entry.paper)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button {
                                    editingTarget = EditingItem(paper: entry.paper, annotation: entry.annotation)
                                } label: {
                                    Label("Note", systemImage: "square.and.pencil")
                                }
                                .tint(.accentColor)
                            }
                    }
                }
                .listStyle(.plain)
            }
        }
        .task(id: papers.map(\.id)) {
            if let scopedPaper {
                annotationStore.loadAnnotations(for: scopedPaper)
            } else {
                annotationStore.loadAllAnnotations(for: papers)
            }
        }
        .macListLayout()
        .modifier(NavigationChrome(
            isEnabled: !isEmbedded,
            title: scopedPaper == nil ? "Notes" : "Paper Notes",
            searchQuery: $searchQuery
        ) {
            checklistButton
            exportMenu
        })
        .alert("Copied Markdown", isPresented: $copiedConfirmation) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Highlights and notes copied to clipboard as Markdown.")
        }
        .alert("Copied Issues", isPresented: $copiedChecklistConfirmation) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Issues copied to clipboard as a Markdown checklist.")
        }
        .sheet(item: $editingTarget) { item in
            NoteEditorSheet(
                excerpt: item.annotation.anchor.textQuote.exact,
                paper: item.paper,
                annotation: item.annotation,
                onSave: { updated in
                    annotationStore.upsert(updated, paper: item.paper)
                },
                onDelete: {
                    annotationStore.deleteAnnotation(id: item.annotation.id, paper: item.paper)
                }
            )
        }
    }

    private struct NavigationChrome<Actions: View>: ViewModifier {
        let isEnabled: Bool
        let title: String
        @Binding var searchQuery: String
        @ViewBuilder let actions: Actions

        func body(content: Content) -> some View {
            if isEnabled {
                content
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
                    .searchable(text: $searchQuery, prompt: "Search highlights, notes, tags")
                    .toolbar { ToolbarItemGroup(placement: .topBarTrailing) { actions } }
            } else {
                content
            }
        }
    }

    private var embeddedSearchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search notes", text: $searchQuery)
                    .textFieldStyle(.plain)
                if !searchQuery.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") { searchQuery = "" }
                        .foregroundStyle(.secondary)
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(.tertiarySystemFill), in: Capsule())
            checklistButton
            exportMenu
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .background(Color(.secondarySystemBackground).opacity(0.55))
    }

    @ViewBuilder
    private var checklistButton: some View {
        if let checklistPaper, annotationStore.annotations(for: checklistPaper.id).contains(where: \.isIssue) {
            Button {
                UIPasteboard.general.string = annotationStore.issuesChecklist(for: checklistPaper)
                copiedChecklistConfirmation = true
            } label: {
                Label("Copy Issues as Checklist", systemImage: "checklist")
            }
        }
    }

    @ViewBuilder
    private var exportMenu: some View {
        if !filteredEntries.isEmpty {
            Menu {
                ShareLink(
                    item: markdownToExport,
                    subject: Text(scopedPaper?.title ?? "PaperVoice Highlights"),
                    preview: SharePreview("Highlights.md")
                ) {
                    Label("Share Markdown", systemImage: "square.and.arrow.up")
                }

                Button {
                    UIPasteboard.general.string = markdownToExport
                    copiedConfirmation = true
                } label: {
                    Label("Copy Markdown", systemImage: "doc.on.doc")
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
        }
    }

    private var filterHeader: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    // Scope pills
                    ForEach(AnnotationFilterScope.allCases) { scope in
                        Button {
                            filterScope = scope
                        } label: {
                            Text(scope == .issues && openIssueCount > 0 ? "Issues \(openIssueCount)" : scope.rawValue)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    filterScope == scope ? Color.accentColor : Color.secondary.opacity(0.14),
                                    in: Capsule()
                                )
                                .foregroundStyle(filterScope == scope ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                    }

                    Divider().frame(height: 18)

                    // Color swatches
                    Button {
                        selectedColorFilter = nil
                    } label: {
                        Text("Any Color")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                selectedColorFilter == nil ? Color.primary.opacity(0.14) : Color.clear,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)

                    ForEach(AnnotationColor.allCases) { color in
                        let isSelected = selectedColorFilter == color
                        Button {
                            selectedColorFilter = isSelected ? nil : color
                        } label: {
                            Circle()
                                .fill(color.swatchColor)
                                .frame(width: 20, height: 20)
                                .overlay(
                                    Circle()
                                        .strokeBorder(.primary, lineWidth: isSelected ? 2 : 0)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Filter by \(color.displayName)")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }

            if filterScope == .issues {
                Picker("Issue status", selection: $issueStatusFilter) {
                    Text("Open").tag(Optional(IssueStatus.open))
                    Text("Resolved").tag(Optional(IssueStatus.resolved))
                    Text("All").tag(Optional<IssueStatus>.none)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
            }

            if scopedPaper == nil && papers.count > 1 {
                HStack {
                    Picker("Paper", selection: $selectedPaperFilterID) {
                        Text("All Papers").tag(Optional<UUID>.none)
                        ForEach(papers) { paper in
                            Text(paper.title).lineLimit(1).tag(Optional(paper.id))
                        }
                    }
                    .pickerStyle(.menu)
                    Spacer()
                    Text("\(filteredEntries.count) item\(filteredEntries.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
            }
        }
        .background(Color(.secondarySystemBackground).opacity(0.55))
    }

    private func annotationRow(paper: Paper, annotation: Annotation) -> some View {
        Button {
            onJumpToAnnotation(paper, annotation)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                if let issue = annotation.issue {
                    Image(systemName: issue.status == .resolved ? "checkmark.circle.fill" : "exclamationmark.bubble.fill")
                        .foregroundStyle(IssueStyle.tint(resolved: issue.status == .resolved))
                        .frame(width: 18)
                        .padding(.top, 2)
                        .accessibilityLabel(issue.status == .resolved ? "Resolved issue" : "Open issue")
                } else {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(annotation.kind.color.swatchColor)
                        .frame(width: 4)
                }

                VStack(alignment: .leading, spacing: 6) {
                    if scopedPaper == nil {
                        Text(paper.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let section = annotation.anchor.sectionHint, !section.isEmpty {
                        Text(section)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }

                    AnnotationExcerptView(annotation: annotation, paper: paper)

                    if let note = annotation.note, !note.isEmpty {
                        Text(note)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                    }

                    if let drawingData = annotation.drawingData,
                       let drawing = try? PKDrawing(data: drawingData),
                       !drawing.bounds.isEmpty {
                        let rect = drawing.bounds.insetBy(dx: -8, dy: -8)
                        let img = drawing.image(from: rect, scale: displayScale)
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 90)
                            .padding(4)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                    }

                    HStack(spacing: 8) {
                        Label(
                            annotation.issue.map { $0.status == .resolved ? "Resolved" : "Issue" }
                                ?? (annotation.kind.isUnderline ? "Underline" : "Highlight"),
                            systemImage: annotation.issue.map { $0.status == .resolved ? "checkmark" : "exclamationmark.bubble" }
                                ?? (annotation.kind.isUnderline ? "underline" : "highlighter")
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                        if !annotation.tags.isEmpty {
                            Text(annotation.tags.map { "#\($0)" }.joined(separator: " "))
                                .font(.caption2)
                                .foregroundStyle(.tint)
                                .lineLimit(1)
                        }

                        Spacer()

                        Text(annotation.updatedAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.vertical, 4)
            .opacity(annotation.isResolvedIssue ? 0.55 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let issue = annotation.issue {
                Button {
                    annotationStore.setIssueStatus(
                        id: annotation.id,
                        status: issue.status == .open ? .resolved : .open,
                        paper: paper
                    )
                } label: {
                    Label(
                        issue.status == .open ? "Resolve Issue" : "Reopen Issue",
                        systemImage: issue.status == .open ? "checkmark.circle" : "arrow.uturn.backward.circle"
                    )
                }
            } else {
                Button {
                    annotationStore.markAsIssue(annotation, paper: paper)
                } label: {
                    Label("Mark as Issue", systemImage: "exclamationmark.bubble")
                }
            }

            Button {
                onJumpToAnnotation(paper, annotation)
            } label: {
                Label("Jump to Location", systemImage: "arrow.forward.circle")
            }

            Button {
                editingTarget = EditingItem(paper: paper, annotation: annotation)
            } label: {
                Label("Edit Note & Sketch", systemImage: "square.and.pencil")
            }

            Button {
                UIPasteboard.general.string = annotation.anchor.textQuote.exact
            } label: {
                Label("Copy Excerpt", systemImage: "doc.on.doc")
            }

            Button(role: .destructive) {
                annotationStore.deleteAnnotation(id: annotation.id, paper: paper)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }
}

import Annotations
import PaperModel
import SwiftUI
import UIKit

struct TableView: View {
    let table: PaperModel.Table
    var blockID: String = ""
    let paperDirectory: URL
    let activeUtterance: Utterance?
    let isBlockActive: Bool
    let theme: ReaderTheme
    let fontSize: Double
    let lineSpacing: Double
    let footnotesByID: [String: Footnote]
    var annotationSegments: [(annotation: Annotation, segment: ResolvedAnchorSegment)] = []
    var searchResults: [PaperSearchResult] = []
    var currentSearchResultID: String? = nil
    let onOpenCrossRef: (String) -> Void
    var onHighlightTableRegion: ((TableCellRange, AnnotationKind?, Bool) -> Void)? = nil
    var onSelectAnnotation: ((Annotation) -> Void)? = nil
    var onRemoveAnnotation: ((Annotation) -> Void)? = nil
    var onMarkIssue: ((Annotation) -> Void)? = nil
    var onHighlightCaptionRange: ((TextPosition, TextPosition, AnnotationKind?, Bool) -> Void)? = nil

    @State private var rangeStartCell: (row: Int, col: Int)? = nil
    @State private var activeCellMenuTarget: CellMenuTarget? = nil

    private struct CellMenuTarget: Identifiable {
        let id = UUID()
        let row: Int
        let col: Int
    }

    private var grid: TableGrid {
        TableGrid(table: table)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if let label = table.label, !label.isEmpty {
                    Text(label)
                        .font(.system(size: max(14, fontSize * 0.85), weight: .semibold))
                        .foregroundStyle(theme.mutedTextColor)
                }

                Spacer()

                if let anchorStart = rangeStartCell {
                    HStack(spacing: 6) {
                        Text("Range from r\(anchorStart.row + 1)·c\(anchorStart.col + 1)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tint)
                        Button("Cancel") {
                            rangeStartCell = nil
                        }
                        .font(.caption2)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(theme.accentColor.opacity(0.12), in: Capsule())
                }
            }

            if !table.caption.isEmpty {
                ParagraphView(
                    inlines: table.caption,
                    rowIndex: nil,
                    blockID: blockID.isEmpty ? nil : blockID,
                    activeUtterance: isCaptionHighlighted ? activeUtterance : nil,
                    isBlockActive: isCaptionHighlighted,
                    theme: theme,
                    fontSize: max(14, fontSize * 0.88),
                    lineSpacing: max(2, lineSpacing - 2),
                    footnotesByID: footnotesByID,
                    highlightSpans: captionHighlightSpans,
                    onOpenCrossRef: onOpenCrossRef,
                    onHighlightRange: onHighlightCaptionRange
                )
            }

            if !table.rows.isEmpty {
                let tableGrid = grid
                ScrollView(.horizontal, showsIndicators: true) {
                    Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 6) {
                        ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIndex, row in
                            let isHeader = rowIndex < table.headerRowCount || row.allSatisfy(\.isHeader)
                            let isRowHighlighted = isRowActive(rowIndex)

                            GridRow {
                                ForEach(Array(row.enumerated()), id: \.offset) { colArrayIdx, cell in
                                    let slot = tableGrid.slot(atArrayRow: rowIndex, arrayColumn: colArrayIdx)
                                    let gridRow = slot?.gridRow ?? rowIndex
                                    let gridCol = slot?.gridColumn ?? colArrayIdx
                                    let cellAnnotation = annotationForCell(row: gridRow, col: gridCol)
                                    let cellSearch = searchMatchForCell(row: gridRow, col: gridCol)
                                    let isRangeAnchor = rangeStartCell?.row == gridRow && rangeStartCell?.col == gridCol

                                    cellContent(
                                        cell: cell,
                                        gridRow: gridRow,
                                        gridCol: gridCol,
                                        isHeader: isHeader,
                                        isRowHighlighted: isRowHighlighted,
                                        cellAnnotation: cellAnnotation,
                                        searchMatch: cellSearch,
                                        isRangeAnchor: isRangeAnchor,
                                        rowCount: tableGrid.rowCount,
                                        columnCount: tableGrid.columnCount
                                    )
                                    .gridCellColumns(max(1, cell.colSpan))
                                }
                            }
                            .padding(.vertical, 3)
                            .padding(.horizontal, 4)
                            .background(rowBackground(isHeader: isHeader, isHighlighted: isRowHighlighted))

                            if rowIndex == max(0, table.headerRowCount - 1) && table.headerRowCount > 0 {
                                Divider()
                            } else if rowIndex < table.rows.count - 1 {
                                Divider().opacity(0.45)
                            }
                        }
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(theme.secondaryBackgroundColor.opacity(0.45))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(theme.mutedTextColor.opacity(0.2), lineWidth: 1)
                    )
                }
                // Wide tables: flash the scroll bar when the table appears so it is clear that
                // more columns sit off to the side.
                .scrollIndicatorsFlash(onAppear: true)
            } else if let imagePath = table.imagePath,
                      let image = UIImage(contentsOfFile: paperDirectory.appendingPathComponent(imagePath).path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            if !table.notes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(table.notes.enumerated()), id: \.offset) { _, note in
                        ParagraphView(
                            inlines: note,
                            theme: theme,
                            fontSize: max(12, fontSize * 0.78),
                            lineSpacing: 2,
                            footnotesByID: footnotesByID,
                            onOpenCrossRef: onOpenCrossRef
                        )
                        .foregroundStyle(theme.mutedTextColor)
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(wholeTableBackgroundColor)
        )
        .popover(item: $activeCellMenuTarget) { target in
            cellPopoverMenu(
                row: target.row,
                col: target.col,
                rowCount: grid.rowCount,
                columnCount: grid.columnCount
            )
            .presentationCompactAdaptation(.popover)
        }
    }

    @ViewBuilder
    private func cellContent(
        cell: TableCell,
        gridRow: Int,
        gridCol: Int,
        isHeader: Bool,
        isRowHighlighted: Bool,
        cellAnnotation: Annotation?,
        searchMatch: (matched: Bool, isCurrent: Bool),
        isRangeAnchor: Bool,
        rowCount: Int,
        columnCount: Int
    ) -> some View {
        let spans = cellTextHighlightSpans(row: gridRow, col: gridCol)
        ParagraphView(
            inlines: cell.content,
            rowIndex: gridRow,
            columnIndex: gridCol,
            activeUtterance: isRowHighlighted ? activeUtterance : nil,
            isBlockActive: isRowHighlighted,
            theme: theme,
            fontSize: max(13, fontSize * 0.82),
            lineSpacing: 2,
            footnotesByID: footnotesByID,
            fontDesign: .default,
            highlightSpans: spans,
            onOpenCrossRef: onOpenCrossRef
        )
        .fontWeight(isHeader || cell.isHeader ? .semibold : .regular)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: 260, alignment: .leading)
        .background(cellBackground(annotation: cellAnnotation, searchMatch: searchMatch, isRangeAnchor: isRangeAnchor))
        .overlay(alignment: .bottom) {
            if let cellAnnotation, let issue = cellAnnotation.issue {
                Rectangle()
                    .fill(IssueStyle.tint(resolved: issue.status == .resolved))
                    .frame(height: issue.status == .resolved ? 1 : 2.5)
                    .padding(.horizontal, 4)
            } else if let cellAnnotation, cellAnnotation.kind.isUnderline {
                Rectangle()
                    .fill(cellAnnotation.kind.color.underlineColor(for: theme))
                    .frame(height: 2)
                    .padding(.horizontal, 4)
            }
        }
        .overlay(alignment: .topTrailing) {
            if let cellAnnotation, let issue = cellAnnotation.issue {
                Image(systemName: issue.status == .resolved ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(IssueStyle.tint(resolved: issue.status == .resolved))
                    .padding(2)
            } else if let cellAnnotation, cellAnnotation.hasNoteContent {
                Circle()
                    .fill(cellAnnotation.kind.color.swatchColor)
                    .frame(width: 6, height: 6)
                    .padding(3)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if let anchor = rangeStartCell {
                let rect = TableCellRange(
                    startRow: anchor.row,
                    endRow: gridRow,
                    startColumn: anchor.col,
                    endColumn: gridCol
                )
                rangeStartCell = nil
                onHighlightTableRegion?(rect, nil, false)
            } else if let existing = cellAnnotation {
                onSelectAnnotation?(existing)
            } else if onHighlightTableRegion != nil {
                activeCellMenuTarget = CellMenuTarget(row: gridRow, col: gridCol)
            }
        }
        .contextMenu {
            if onHighlightTableRegion != nil {
                if let existing = cellAnnotation {
                    Button {
                        onSelectAnnotation?(existing)
                    } label: {
                        Label("Edit Cell Highlight & Note", systemImage: "square.and.pencil")
                    }

                    if let onMarkIssue, !existing.isIssue {
                        Button {
                            onMarkIssue(existing)
                        } label: {
                            Label("Mark as Issue", systemImage: "exclamationmark.bubble")
                        }
                    }

                    if let onRemoveAnnotation {
                        Button(role: .destructive) {
                            onRemoveAnnotation(existing)
                        } label: {
                            Label("Remove Highlight", systemImage: "trash")
                        }
                    }
                }

                if let anchor = rangeStartCell {
                    Button {
                        let rect = TableCellRange(
                            startRow: anchor.row,
                            endRow: gridRow,
                            startColumn: anchor.col,
                            endColumn: gridCol
                        )
                        rangeStartCell = nil
                        onHighlightTableRegion?(rect, nil, false)
                    } label: {
                        Label("Highlight Rectangular Range to Here", systemImage: "rectangle.dashed.badge.record")
                    }
                }

                Button {
                    onHighlightTableRegion?(.singleCell(row: gridRow, column: gridCol), nil, false)
                } label: {
                    Label("Highlight Cell", systemImage: "highlighter")
                }

                Button {
                    onHighlightTableRegion?(.row(gridRow, columnCount: columnCount), nil, false)
                } label: {
                    Label("Highlight Row \(gridRow + 1)", systemImage: "rectangle.split.1x2")
                }

                Button {
                    onHighlightTableRegion?(.column(gridCol, rowCount: rowCount), nil, false)
                } label: {
                    Label("Highlight Column \(gridCol + 1)", systemImage: "rectangle.split.2x1")
                }

                Button {
                    rangeStartCell = (gridRow, gridCol)
                } label: {
                    Label("Start Rectangular Cell Selection", systemImage: "selection.pin.in.out")
                }

                if cellAnnotation?.isIssue != true {
                    Button {
                        onHighlightTableRegion?(.singleCell(row: gridRow, column: gridCol), .issue, false)
                    } label: {
                        Label("Mark Cell as Issue", systemImage: "exclamationmark.bubble")
                    }
                    Button {
                        onHighlightTableRegion?(.singleCell(row: gridRow, column: gridCol), .issue, true)
                    } label: {
                        Label("Mark Cell as Issue with Note…", systemImage: "exclamationmark.bubble.fill")
                    }
                    Button {
                        onHighlightTableRegion?(.row(gridRow, columnCount: columnCount), .issue, false)
                    } label: {
                        Label("Mark Row as Issue", systemImage: "exclamationmark.bubble")
                    }
                }

                Button {
                    onHighlightTableRegion?(.singleCell(row: gridRow, column: gridCol), nil, true)
                } label: {
                    Label("Add Note to Cell", systemImage: "square.and.pencil")
                }
            }
        }
    }

    private func cellPopoverMenu(row: Int, col: Int, rowCount: Int, columnCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Table Cell r\(row + 1)·c\(col + 1)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                ForEach(AnnotationColor.allCases) { color in
                    Button {
                        activeCellMenuTarget = nil
                        onHighlightTableRegion?(.singleCell(row: row, column: col), .highlight(color), false)
                    } label: {
                        Circle()
                            .fill(color.swatchColor)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Highlight cell \(color.displayName)")
                }
            }

            Divider()

            Button {
                activeCellMenuTarget = nil
                onHighlightTableRegion?(.row(row, columnCount: columnCount), nil, false)
            } label: {
                Label("Highlight Row \(row + 1)", systemImage: "rectangle.split.1x2")
            }

            Button {
                activeCellMenuTarget = nil
                onHighlightTableRegion?(.column(col, rowCount: rowCount), nil, false)
            } label: {
                Label("Highlight Column \(col + 1)", systemImage: "rectangle.split.2x1")
            }

            Button {
                activeCellMenuTarget = nil
                rangeStartCell = (row, col)
            } label: {
                Label("Select Cell Range…", systemImage: "selection.pin.in.out")
            }

            Button {
                activeCellMenuTarget = nil
                onHighlightTableRegion?(.singleCell(row: row, column: col), nil, true)
            } label: {
                Label("Add Note", systemImage: "square.and.pencil")
            }
        }
        .font(.subheadline)
        .padding(14)
    }

    // MARK: - Helpers

    private var captionHighlightSpans: [TextHighlightSpan] {
        var spans: [TextHighlightSpan] = []
        for entry in annotationSegments {
            if case .textRange(_, let row, _, let sInl, let sOff, let eInl, let eOff) = entry.segment.coverage,
               row == nil {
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
        for res in searchResults where res.source == .caption {
            let isCurrent = (res.id == currentSearchResultID)
            spans.append(TextHighlightSpan(
                id: "search-\(res.id)",
                startInline: res.anchor.start.position.inline,
                startOffset: res.anchor.start.position.offset,
                endInline: res.anchor.end.position.inline,
                endOffset: res.anchor.end.position.offset,
                source: .searchMatch(isCurrent: isCurrent)
            ))
        }
        return spans
    }

    private func annotationForCell(row: Int, col: Int) -> Annotation? {
        for entry in annotationSegments {
            switch entry.segment.coverage {
            case .wholeBlock:
                return entry.annotation
            case .tableRegion(let region):
                if region.contains(row: row, column: col) {
                    return entry.annotation
                }
            case .textRange(_, let r, let c, _, _, _, _):
                if r == row && c == col {
                    return entry.annotation
                }
            }
        }
        return nil
    }

    private func cellTextHighlightSpans(row: Int, col: Int) -> [TextHighlightSpan] {
        var spans: [TextHighlightSpan] = []
        for entry in annotationSegments {
            if case .textRange(_, let r, let c, let sInl, let sOff, let eInl, let eOff) = entry.segment.coverage,
               r == row && c == col {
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
        for res in searchResults {
            if case .tableCell(let sr, let sc) = res.source, sr == row && sc == col {
                spans.append(TextHighlightSpan(
                    id: "search-\(res.id)",
                    startInline: res.anchor.start.position.inline,
                    startOffset: res.anchor.start.position.offset,
                    endInline: res.anchor.end.position.inline,
                    endOffset: res.anchor.end.position.offset,
                    source: .searchMatch(isCurrent: res.id == currentSearchResultID)
                ))
            }
        }
        return spans
    }

    private func searchMatchForCell(row: Int, col: Int) -> (matched: Bool, isCurrent: Bool) {
        var matched = false
        var isCurrent = false
        for res in searchResults {
            if case .tableCell(let sr, let sc) = res.source, sr == row && sc == col {
                matched = true
                if res.id == currentSearchResultID { isCurrent = true }
            }
        }
        return (matched, isCurrent)
    }

    private var wholeTableBackgroundColor: Color {
        if isBlockActive && activeUtterance?.start == nil {
            return theme.blockHighlightBackgroundColor
        }
        for entry in annotationSegments {
            if case .wholeBlock = entry.segment.coverage, !entry.annotation.kind.isUnderline {
                return entry.annotation.kind.color.highlightFill(for: theme)
            }
        }
        return .clear
    }

    private func cellBackground(
        annotation: Annotation?,
        searchMatch: (matched: Bool, isCurrent: Bool),
        isRangeAnchor: Bool
    ) -> some View {
        let fill: Color = {
            if searchMatch.isCurrent { return theme.searchCurrentMatchColor }
            if searchMatch.matched { return theme.searchMatchColor }
            if let annotation, let issue = annotation.issue {
                return issue.status == .resolved ? .clear : IssueStyle.color.opacity(0.14)
            }
            if let annotation, !annotation.kind.isUnderline {
                return annotation.kind.color.highlightFill(for: theme)
            }
            return .clear
        }()
        return RoundedRectangle(cornerRadius: 6)
            .fill(fill)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isRangeAnchor ? theme.accentColor : .clear, lineWidth: isRangeAnchor ? 1.5 : 0)
            )
    }

    private var isCaptionHighlighted: Bool {
        guard isBlockActive else { return false }
        return activeUtterance?.start?.row == nil
    }

    private func isRowActive(_ rowIndex: Int) -> Bool {
        guard isBlockActive else { return false }
        if let row = activeUtterance?.start?.row {
            return row == rowIndex
        }
        return false
    }

    private func rowBackground(isHeader: Bool, isHighlighted: Bool) -> Color {
        if isHighlighted {
            return theme.highlightBackgroundColor
        }
        if isHeader {
            return theme.secondaryBackgroundColor.opacity(0.85)
        }
        return .clear
    }
}

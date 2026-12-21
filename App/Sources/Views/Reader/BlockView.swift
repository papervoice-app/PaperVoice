import Annotations
import PaperModel
import SwiftUI
import UIKit

struct BlockView: View {
    let block: Block
    let paperDirectory: URL
    let activeUtterance: Utterance?
    let theme: ReaderTheme
    let fontSize: Double
    let lineSpacing: Double
    let footnotesByID: [String: Footnote]
    var isCollapsibleHeading: Bool = false
    var isCollapsed: Bool = false
    var isFlashed: Bool = false
    var blockAnnotations: [(annotation: Annotation, segment: ResolvedAnchorSegment)] = []
    var searchResults: [PaperSearchResult] = []
    var currentSearchResultID: String? = nil
    var doubleTapToHighlight: Bool = false
    var isPencilEraserActive: Bool = false
    var hasPendingRangeStart: Bool = false
    var isRangeStartBlock: Bool = false
    var onToggleCollapse: (() -> Void)? = nil
    let onTapPlay: (Block) -> Void
    let onShowOriginalPage: (Int) -> Void
    let onOpenCrossRef: (String) -> Void
    var onAskAboutBlock: ((Block) -> Void)? = nil
    var onTapSentence: ((String, TextPosition, CGRect) -> Void)? = nil
    var onDoubleTapSentence: ((String, TextPosition) -> Void)? = nil
    var onTapExistingAnnotation: ((UUID, CGRect) -> Void)? = nil
    var onHighlightTextRange: ((String, TextPosition, TextPosition, AnnotationKind?, Bool) -> Void)? = nil
    var onHighlightWholeBlock: ((Block, AnnotationKind?, Bool) -> Void)? = nil
    var onHighlightTableRegion: ((String, TableCellRange, AnnotationKind?, Bool) -> Void)? = nil
    var onPencilTapSentence: ((String, TextPosition) -> Void)? = nil
    var onPencilStrokeRange: ((String, TextPosition, TextPosition) -> Void)? = nil
    var onEditAnnotation: ((Annotation) -> Void)? = nil
    /// Opens the colour / note / remove menu for a highlight on a table cell or equation.
    var onShowAnnotationMenu: ((Annotation) -> Void)? = nil
    var onRemoveAnnotation: ((Annotation) -> Void)? = nil
    var onMarkIssue: ((Annotation) -> Void)? = nil
    var onStartMultiBlockRange: ((Block) -> Void)? = nil
    var onFinishMultiBlockRange: ((Block) -> Void)? = nil

    private var isBlockActive: Bool {
        activeUtterance?.blockID == block.id
    }

    private var supportsAskAboutThis: Bool {
        switch block.kind {
        case .paragraph, .table, .figure, .equation:
            return true
        case .heading, .list, .code, .reference:
            return false
        }
    }

    private var uniqueBlockAnnotations: [Annotation] {
        var seen: Set<UUID> = []
        var items: [Annotation] = []
        for entry in blockAnnotations {
            if seen.insert(entry.annotation.id).inserted {
                items.append(entry.annotation)
            }
        }
        return items
    }

    private var wholeBlockAnnotations: [Annotation] {
        blockAnnotations.compactMap { entry in
            if case .wholeBlock = entry.segment.coverage {
                return entry.annotation
            }
            return nil
        }
    }

    private var marginIssueAnnotation: Annotation? {
        let issues = uniqueBlockAnnotations.filter(\.isIssue)
        return issues.first(where: \.isOpenIssue) ?? issues.first
    }

    private var marginNoteAnnotation: Annotation? {
        uniqueBlockAnnotations.first(where: \.hasNoteContent)
    }

    private var isWholeBlockSearchMatch: Bool {
        searchResults.contains { isWholeBlockSearchSource($0.source) }
    }

    private var isCurrentWholeBlockSearchMatch: Bool {
        guard let currentSearchResultID else { return false }
        return searchResults.contains {
            $0.id == currentSearchResultID && isWholeBlockSearchSource($0.source)
        }
    }

    private func isWholeBlockSearchSource(_ source: PaperSearchResult.MatchSource) -> Bool {
        switch source {
        case .equationLatex, .equationSpoken, .code, .heading:
            return true
        default:
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            blockContent

            HandwrittenBlockCard(
                annotations: uniqueBlockAnnotations,
                theme: theme,
                onTapAnnotation: { annotation in
                    onEditAnnotation?(annotation)
                }
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(wholeBlockBackground)
        .contentShape(Rectangle())
        .onTapGesture {
            if hasPendingRangeStart, let onFinishMultiBlockRange {
                onFinishMultiBlockRange(block)
            } else if isCollapsibleHeading, let onToggleCollapse {
                onToggleCollapse()
            } else if case .equation = block.kind, let existing = wholeBlockAnnotations.first {
                (onShowAnnotationMenu ?? onEditAnnotation)?(existing)
            } else {
                onTapPlay(block)
            }
        }
        .contextMenu {
            if isCollapsibleHeading, let onToggleCollapse {
                Button(
                    isCollapsed ? "Expand Section" : "Collapse Section",
                    systemImage: isCollapsed ? "chevron.down" : "chevron.right"
                ) {
                    onToggleCollapse()
                }
            }
            Button("Play from here", systemImage: "play.fill") {
                onTapPlay(block)
            }

            if hasPendingRangeStart, let onFinishMultiBlockRange {
                Button("Highlight to Here", systemImage: "highlighter") {
                    onFinishMultiBlockRange(block)
                }
            } else if let onStartMultiBlockRange {
                Button("Start Multi-Block Highlight", systemImage: "selection.pin.in.out") {
                    onStartMultiBlockRange(block)
                }
            }

            if let onHighlightWholeBlock {
                Button("Highlight Block", systemImage: "highlighter") {
                    onHighlightWholeBlock(block, nil, false)
                }
                Button("Add Note to Block", systemImage: "square.and.pencil") {
                    onHighlightWholeBlock(block, nil, true)
                }
                if !wholeBlockAnnotations.contains(where: \.isIssue) {
                    Button("Mark Block as Issue", systemImage: "exclamationmark.bubble") {
                        onHighlightWholeBlock(block, .issue, false)
                    }
                    Button("Mark Block as Issue with Note…", systemImage: "exclamationmark.bubble.fill") {
                        onHighlightWholeBlock(block, .issue, true)
                    }
                }
            }

            if supportsAskAboutThis, let onAskAboutBlock {
                Button("Ask about this", systemImage: "sparkles") {
                    onAskAboutBlock(block)
                }
            }
            if let pageIndex = block.pageIndex {
                Button("Show Original Page (\(pageIndex + 1))", systemImage: "doc.text.magnifyingglass") {
                    onShowOriginalPage(pageIndex)
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if let issue = marginIssueAnnotation {
                let resolved = issue.isResolvedIssue
                Button {
                    (onShowAnnotationMenu ?? onEditAnnotation)?(issue)
                } label: {
                    Image(systemName: resolved ? "checkmark.circle.fill" : "exclamationmark.bubble.fill")
                        .font(.caption)
                        .foregroundStyle(IssueStyle.tint(resolved: resolved))
                        .padding(4)
                }
                .buttonStyle(.plain)
                .offset(x: -22, y: 0)
                .accessibilityLabel(resolved ? "Resolved issue" : "Open issue")
            }
        }
        .overlay(alignment: .leading) {
            if let noteItem = marginNoteAnnotation, !noteItem.isIssue {
                Button {
                    onEditAnnotation?(noteItem)
                } label: {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(noteItem.kind.color.swatchColor)
                        .frame(width: 3)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .offset(x: -6)
                .accessibilityLabel("Block has note")
            }
        }
        .overlay(alignment: .topTrailing) {
            if isBlockActive, let pageIndex = block.pageIndex {
                Button {
                    onShowOriginalPage(pageIndex)
                } label: {
                    Label("p.\(pageIndex + 1)", systemImage: "doc.text")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(4)
            }
        }
    }

    private var handlesOwnHighlightBackground: Bool {
        switch block.kind {
        case .equation, .table, .figure, .code:
            return true
        case .heading, .paragraph, .list, .reference:
            return false
        }
    }

    private var wholeBlockBackground: some View {
        let shouldTintBlock = isBlockActive && activeUtterance?.start == nil && activeUtterance?.end == nil
        let wholeColor: Color = {
            if isRangeStartBlock { return theme.accentColor.opacity(0.16) }
            if isFlashed { return theme.accentColor.opacity(0.20) }
            if shouldTintBlock { return theme.blockHighlightBackgroundColor }
            if !handlesOwnHighlightBackground, let firstWhole = wholeBlockAnnotations.first, !firstWhole.kind.isUnderline {
                return firstWhole.kind.color.highlightFill(for: theme)
            }
            return .clear
        }()

        let strokeColor: Color = {
            if isRangeStartBlock { return theme.accentColor.opacity(0.75) }
            if isFlashed { return theme.accentColor.opacity(0.65) }
            return .clear
        }()

        return RoundedRectangle(cornerRadius: 10)
            .fill(wholeColor)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(strokeColor, lineWidth: strokeColor == .clear ? 0 : 1.5)
            )
            .animation(.easeInOut(duration: 0.25), value: isFlashed)
    }

    @ViewBuilder
    private var blockContent: some View {
        switch block.kind {
        case .heading(let level, let number, let text):
            headingView(level: level, number: number, text: text)

        case .paragraph(let inlines):
            ParagraphView(
                inlines: inlines,
                blockID: block.id,
                activeUtterance: isBlockActive ? activeUtterance : nil,
                isBlockActive: isBlockActive,
                theme: theme,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                footnotesByID: footnotesByID,
                highlightSpans: textSpans(item: nil),
                doubleTapToHighlight: doubleTapToHighlight,
                isPencilEraserActive: isPencilEraserActive,
                onOpenCrossRef: onOpenCrossRef,
                onTapSentence: onTapSentence.map { cb in { pos, rect in cb(block.id, pos, rect) } },
                onDoubleTapSentence: onDoubleTapSentence.map { cb in { pos in cb(block.id, pos) } },
                onTapExistingAnnotation: onTapExistingAnnotation,
                onHighlightRange: onHighlightTextRange.map { cb in { s, e, kind, openNote in cb(block.id, s, e, kind, openNote) } },
                onPencilTapSentence: onPencilTapSentence.map { cb in { pos in cb(block.id, pos) } },
                onPencilStrokeRange: onPencilStrokeRange.map { cb in { s, e in cb(block.id, s, e) } }
            )

        case .list(let ordered, let items):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, itemInlines in
                    // Avoid double bullets on already-imported papers whose item text still carries a literal bullet.
                    let hasLeadingBullet = !ordered && Self.startsWithBullet(itemInlines)
                    HStack(alignment: .firstTextBaseline, spacing: hasLeadingBullet ? 0 : 8) {
                        if !hasLeadingBullet {
                            Text(ordered ? "\(idx + 1)." : "•")
                                .font(.system(size: fontSize, weight: .medium, design: .serif))
                                .foregroundStyle(theme.mutedTextColor)
                                .frame(minWidth: ordered ? 22 : 12, alignment: .trailing)
                        }

                        ParagraphView(
                            inlines: itemInlines,
                            itemIndex: idx,
                            blockID: block.id,
                            activeUtterance: isBlockActive ? activeUtterance : nil,
                            isBlockActive: isBlockActive,
                            theme: theme,
                            fontSize: fontSize,
                            lineSpacing: lineSpacing,
                            footnotesByID: footnotesByID,
                            highlightSpans: textSpans(item: idx),
                            doubleTapToHighlight: doubleTapToHighlight,
                            isPencilEraserActive: isPencilEraserActive,
                            onOpenCrossRef: onOpenCrossRef,
                            onTapSentence: onTapSentence.map { cb in { pos, rect in cb(block.id, pos, rect) } },
                            onDoubleTapSentence: onDoubleTapSentence.map { cb in { pos in cb(block.id, pos) } },
                            onTapExistingAnnotation: onTapExistingAnnotation,
                            onHighlightRange: onHighlightTextRange.map { cb in { s, e, kind, openNote in cb(block.id, s, e, kind, openNote) } },
                            onPencilTapSentence: onPencilTapSentence.map { cb in { pos in cb(block.id, pos) } },
                            onPencilStrokeRange: onPencilStrokeRange.map { cb in { s, e in cb(block.id, s, e) } }
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 4)
                }
            }

        case .equation(let equation):
            EquationView(
                equation: equation,
                paperDirectory: paperDirectory,
                isActive: isBlockActive,
                theme: theme,
                fontSize: fontSize,
                blockAnnotations: wholeBlockAnnotations,
                isSearchMatch: isWholeBlockSearchMatch,
                isCurrentSearchMatch: isCurrentWholeBlockSearchMatch,
                onHighlightEquation: onHighlightWholeBlock.map { cb in { kind, openNote in cb(block, kind, openNote) } },
                onSelectAnnotation: onShowAnnotationMenu ?? onEditAnnotation,
                onRemoveAnnotation: onRemoveAnnotation,
                onMarkIssue: onMarkIssue
            )

        case .table(let table):
            TableView(
                table: table,
                blockID: block.id,
                paperDirectory: paperDirectory,
                activeUtterance: isBlockActive ? activeUtterance : nil,
                isBlockActive: isBlockActive,
                theme: theme,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                footnotesByID: footnotesByID,
                annotationSegments: blockAnnotations,
                searchResults: searchResults,
                currentSearchResultID: currentSearchResultID,
                onOpenCrossRef: onOpenCrossRef,
                onHighlightTableRegion: onHighlightTableRegion.map { cb in { region, kind, openNote in cb(block.id, region, kind, openNote) } },
                onSelectAnnotation: onShowAnnotationMenu ?? onEditAnnotation,
                onRemoveAnnotation: onRemoveAnnotation,
                onMarkIssue: onMarkIssue,
                onHighlightCaptionRange: onHighlightTextRange.map { cb in { s, e, kind, openNote in cb(block.id, s, e, kind, openNote) } }
            )

        case .figure(let figure):
            FigureView(
                figure: figure,
                blockID: block.id,
                paperDirectory: paperDirectory,
                activeUtterance: isBlockActive ? activeUtterance : nil,
                isBlockActive: isBlockActive,
                theme: theme,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                footnotesByID: footnotesByID,
                wholeBlockAnnotations: wholeBlockAnnotations,
                captionHighlightSpans: textSpans(item: nil),
                doubleTapToHighlight: doubleTapToHighlight,
                isPencilEraserActive: isPencilEraserActive,
                onOpenCrossRef: onOpenCrossRef,
                onTapCaptionSentence: onTapSentence.map { cb in { pos, rect in cb(block.id, pos, rect) } },
                onDoubleTapCaptionSentence: onDoubleTapSentence.map { cb in { pos in cb(block.id, pos) } },
                onTapExistingAnnotation: onTapExistingAnnotation,
                onHighlightCaptionRange: onHighlightTextRange.map { cb in { s, e, kind, openNote in cb(block.id, s, e, kind, openNote) } },
                onPencilTapSentence: onPencilTapSentence.map { cb in { pos in cb(block.id, pos) } },
                onPencilStrokeRange: onPencilStrokeRange.map { cb in { s, e in cb(block.id, s, e) } }
            )

        case .code(let caption, let text):
            CodeView(
                caption: caption,
                blockID: block.id,
                text: text,
                activeUtterance: isBlockActive ? activeUtterance : nil,
                isBlockActive: isBlockActive,
                theme: theme,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                footnotesByID: footnotesByID,
                wholeBlockAnnotations: wholeBlockAnnotations,
                isSearchMatch: isWholeBlockSearchMatch,
                isCurrentSearchMatch: isCurrentWholeBlockSearchMatch,
                onOpenCrossRef: onOpenCrossRef
            )

        case .reference(let label, let content):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let label, !label.isEmpty {
                    Text(label)
                        .font(.system(size: max(13, fontSize * 0.85), weight: .semibold, design: .serif))
                        .foregroundStyle(theme.mutedTextColor)
                }
                ParagraphView(
                    inlines: content,
                    blockID: block.id,
                    activeUtterance: isBlockActive ? activeUtterance : nil,
                    isBlockActive: isBlockActive,
                    theme: theme,
                    fontSize: max(14, fontSize * 0.88),
                    lineSpacing: max(2, lineSpacing - 2),
                    footnotesByID: footnotesByID,
                    highlightSpans: textSpans(item: nil),
                    doubleTapToHighlight: doubleTapToHighlight,
                    isPencilEraserActive: isPencilEraserActive,
                    onOpenCrossRef: onOpenCrossRef,
                    onTapSentence: onTapSentence.map { cb in { pos, rect in cb(block.id, pos, rect) } },
                    onDoubleTapSentence: onDoubleTapSentence.map { cb in { pos in cb(block.id, pos) } },
                    onTapExistingAnnotation: onTapExistingAnnotation,
                    onHighlightRange: onHighlightTextRange.map { cb in { s, e, kind, openNote in cb(block.id, s, e, kind, openNote) } },
                    onPencilTapSentence: onPencilTapSentence.map { cb in { pos in cb(block.id, pos) } },
                    onPencilStrokeRange: onPencilStrokeRange.map { cb in { s, e in cb(block.id, s, e) } }
                )
            }
        }
    }

    private func textSpans(item: Int?) -> [TextHighlightSpan] {
        var spans: [TextHighlightSpan] = []

        for entry in blockAnnotations {
            switch entry.segment.coverage {
            case .textRange(let segItem, let segRow, _, let sInl, let sOff, let eInl, let eOff):
                if segItem == item && segRow == nil {
                    spans.append(TextHighlightSpan(
                        id: entry.annotation.id.uuidString,
                        startInline: sInl,
                        startOffset: sOff,
                        endInline: eInl,
                        endOffset: eOff,
                        source: .forAnnotation(entry.annotation)
                    ))
                }
            case .wholeBlock:
                // Whole-block highlight on paragraph/list/caption via multi-block selection
                if case .paragraph(let inlines) = block.kind, !inlines.isEmpty {
                    spans.append(TextHighlightSpan(
                        id: "\(entry.annotation.id.uuidString)-whole",
                        startInline: 0,
                        startOffset: 0,
                        endInline: inlines.count - 1,
                        endOffset: inlines.last!.displayText.count,
                        source: .forAnnotation(entry.annotation)
                    ))
                } else if case .list(_, let items) = block.kind, let item, items.indices.contains(item), !items[item].isEmpty {
                    spans.append(TextHighlightSpan(
                        id: "\(entry.annotation.id.uuidString)-whole-\(item)",
                        startInline: 0,
                        startOffset: 0,
                        endInline: items[item].count - 1,
                        endOffset: items[item].last!.displayText.count,
                        source: .forAnnotation(entry.annotation)
                    ))
                }
            case .tableRegion:
                break
            }
        }

        for res in searchResults {
            let matchesItem: Bool = switch res.source {
            case .prose, .caption, .reference, .inlineMathLatex, .inlineMathSpoken:
                item == nil
            case .listItem(let idx):
                item == idx
            default:
                false
            }
            if matchesItem {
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

    private func headingView(level: Int, number: String?, text: String) -> some View {
        let scale: Double = switch level {
        case 1: 1.28
        case 2: 1.13
        default: 1.03
        }
        let weight: Font.Weight = level <= 2 ? .bold : .semibold
        let fullTitle = if let number, !number.isEmpty {
            "\(number)  \(text)"
        } else {
            text
        }
        let headingBg: Color = {
            if isBlockActive { return theme.highlightBackgroundColor }
            if isCurrentWholeBlockSearchMatch { return theme.searchCurrentMatchColor }
            if isWholeBlockSearchMatch { return theme.searchMatchColor }
            return .clear
        }()
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            nonHyphenatedHeadingText(fullTitle)
                .font(.system(size: fontSize * scale, weight: weight, design: .serif))
                .foregroundStyle(theme.textColor)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if isCollapsibleHeading {
                Image(systemName: "chevron.right")
                    .font(.system(size: max(12, fontSize * 0.65), weight: .semibold))
                    .foregroundStyle(theme.mutedTextColor)
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .animation(.easeInOut(duration: 0.2), value: isCollapsed)
            }
        }
        .padding(.top, level == 1 ? 14 : 8)
        .padding(.bottom, 2)
        .padding(.horizontal, (isBlockActive || isWholeBlockSearchMatch) ? 6 : 0)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(headingBg)
        )
    }

    private static let leadingBulletCharacters = Set("•·∙◦▪‣●○■□⁃∗")

    private static func startsWithBullet(_ inlines: [Inline]) -> Bool {
        let leading = inlines.displayText.drop(while: { $0.isWhitespace })
        guard let first = leading.first else { return false }
        if leadingBulletCharacters.contains(first) { return true }
        if (first == "-" || first == "–" || first == "—"), leading.dropFirst().first?.isWhitespace == true {
            return true
        }
        return false
    }

    private func nonHyphenatedHeadingText(_ string: String) -> Text {
        var attr = AttributedString(string)
        let style = NSMutableParagraphStyle()
        style.hyphenationFactor = 0
        attr.uiKit.paragraphStyle = style
        return Text(attr)
    }
}

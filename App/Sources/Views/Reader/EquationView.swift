import Annotations
import PaperModel
import SwiftUI
import UIKit

struct EquationView: View {
    let equation: Equation
    let paperDirectory: URL
    let isActive: Bool
    let theme: ReaderTheme
    let fontSize: Double
    var blockAnnotations: [Annotation] = []
    var isSearchMatch: Bool = false
    var isCurrentSearchMatch: Bool = false
    var onHighlightEquation: ((AnnotationKind?, Bool) -> Void)? = nil
    var onSelectAnnotation: ((Annotation) -> Void)? = nil
    var onRemoveAnnotation: ((Annotation) -> Void)? = nil
    var onMarkIssue: ((Annotation) -> Void)? = nil

    /// For LaTeX recovered from a PDF: show the PDF's own crop instead of the typeset equation.
    @State private var showsOriginalImage = false

    /// The crop of the PDF equation, offered next to recovered LaTeX so it can be checked.
    private var hasRecoveredLatexWithImage: Bool {
        guard equation.latexSource != nil,
              let latex = equation.latex, !latex.isEmpty,
              let path = equation.imagePath, !path.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: paperDirectory.appendingPathComponent(path).path)
    }

    private var primaryAnnotation: Annotation? {
        blockAnnotations.first
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            // Shrink wide equations to fit the column (down to 72%); scroll only beyond that.
            ViewThatFits(in: .horizontal) {
                equationContent(scale: 1.0).padding(.vertical, 6)
                equationContent(scale: 0.86).padding(.vertical, 6)
                equationContent(scale: 0.72).padding(.vertical, 6)
                ScrollView(.horizontal, showsIndicators: false) {
                    equationContent(scale: 0.72).padding(.vertical, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let number = equation.number, !number.isEmpty {
                Text(number)
                    .font(.system(size: max(14, fontSize * 0.85), design: .serif))
                    .foregroundStyle(theme.mutedTextColor)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(equationBackground)
        .overlay(alignment: .bottom) {
            if let issue = primaryAnnotation?.issue {
                Rectangle()
                    .fill(IssueStyle.tint(resolved: issue.status == .resolved))
                    .frame(height: issue.status == .resolved ? 1 : 2.5)
                    .padding(.horizontal, 10)
            } else if let primary = primaryAnnotation, primary.kind.isUnderline {
                Rectangle()
                    .fill(primary.kind.color.underlineColor(for: theme))
                    .frame(height: 2.5)
                    .padding(.horizontal, 10)
            }
        }
        .contextMenu {
            if let onHighlightEquation {
                if let primary = primaryAnnotation {
                    Button {
                        onSelectAnnotation?(primary)
                    } label: {
                        Label("Edit Highlight & Note", systemImage: "square.and.pencil")
                    }

                    if let onMarkIssue, !primary.isIssue {
                        Button {
                            onMarkIssue(primary)
                        } label: {
                            Label("Mark as Issue", systemImage: "exclamationmark.bubble")
                        }
                    }

                    if let onRemoveAnnotation {
                        Button(role: .destructive) {
                            onRemoveAnnotation(primary)
                        } label: {
                            Label("Remove Highlight", systemImage: "trash")
                        }
                    }
                } else {
                    Button {
                        onHighlightEquation(nil, false)
                    } label: {
                        Label("Highlight Equation", systemImage: "highlighter")
                    }

                    Menu("Highlight Color", systemImage: "paintpalette") {
                        ForEach(AnnotationColor.allCases) { color in
                            Button(color.displayName) {
                                onHighlightEquation(.highlight(color), false)
                            }
                        }
                        Button("Underline") {
                            onHighlightEquation(.underline(.blue), false)
                        }
                    }

                    Button {
                        onHighlightEquation(nil, true)
                    } label: {
                        Label("Add Note", systemImage: "square.and.pencil")
                    }

                    Button {
                        onHighlightEquation(.issue, false)
                    } label: {
                        Label("Mark as Issue", systemImage: "exclamationmark.bubble")
                    }

                    Button {
                        onHighlightEquation(.issue, true)
                    } label: {
                        Label("Mark as Issue with Note…", systemImage: "exclamationmark.bubble.fill")
                    }
                }
            }

            if hasRecoveredLatexWithImage {
                Button {
                    showsOriginalImage.toggle()
                } label: {
                    if showsOriginalImage {
                        Label("Show Typeset Equation", systemImage: "function")
                    } else {
                        Label("Show Original", systemImage: "photo")
                    }
                }
            }

            if let latex = equation.latex?.trimmingCharacters(in: .whitespacesAndNewlines), !latex.isEmpty {
                Button {
                    UIPasteboard.general.string = latex
                } label: {
                    Label("Copy as LaTeX", systemImage: "function")
                }
            }
        }
    }

    private var equationBackground: some View {
        let fill: Color = {
            if isActive {
                return theme.blockHighlightBackgroundColor
            }
            if isCurrentSearchMatch {
                return theme.searchCurrentMatchColor
            }
            if isSearchMatch {
                return theme.searchMatchColor
            }
            if let primary = primaryAnnotation, let issue = primary.issue {
                return issue.status == .resolved ? theme.secondaryBackgroundColor.opacity(0.45) : IssueStyle.color.opacity(0.14)
            }
            if let primary = primaryAnnotation, !primary.kind.isUnderline {
                return primary.kind.color.highlightFill(for: theme)
            }
            return theme.secondaryBackgroundColor.opacity(0.45)
        }()

        let borderColor: Color = {
            if isCurrentSearchMatch { return theme.searchCurrentMatchColor }
            if isSearchMatch { return theme.searchMatchColor }
            if let primary = primaryAnnotation, let issue = primary.issue {
                return IssueStyle.tint(resolved: issue.status == .resolved).opacity(0.55)
            }
            if let primary = primaryAnnotation {
                return primary.kind.color.swatchColor.opacity(0.55)
            }
            return .clear
        }()

        return RoundedRectangle(cornerRadius: 10)
            .fill(fill)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(borderColor, lineWidth: borderColor == .clear ? 0 : 1.5)
            )
    }

    @ViewBuilder
    private func equationContent(scale: Double) -> some View {
        if showsOriginalImage, hasRecoveredLatexWithImage,
           let imagePath = equation.imagePath,
           let image = loadLocalImage(relativePath: imagePath) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 90)
        } else if let latex = equation.latex,
           !latex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           InlineMathCache.canParse(latex) {
            SwiftMathDisplayView(
                latex: latex,
                fontSize: CGFloat(fontSize * 1.05 * scale),
                textColor: theme.uiTextColor
            )
            .fixedSize()
        } else if let imagePath = equation.imagePath,
                  let image = loadLocalImage(relativePath: imagePath) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 90)
        } else if let raw = equation.rawText, !raw.isEmpty {
            Text(raw)
                .font(.system(size: fontSize * 0.9, design: .monospaced))
                .foregroundStyle(theme.textColor)
        } else if let latex = equation.latex, !latex.isEmpty {
            Text(latex)
                .font(.system(size: fontSize * 0.9, design: .monospaced))
                .foregroundStyle(theme.textColor)
        }
    }

    private func loadLocalImage(relativePath: String) -> UIImage? {
        let url = paperDirectory.appendingPathComponent(relativePath)
        return UIImage(contentsOfFile: url.path)
    }
}

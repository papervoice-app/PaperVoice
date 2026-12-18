import Foundation

/// A paper converted into a reflowable, speakable document.
/// Stored as `paper.json` inside the paper's folder; image paths are relative to that folder.
public struct Paper: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var title: String
    public var authors: [String]
    public var arxivID: String?
    public var source: ImportSource
    public var blocks: [Block]
    public var footnotes: [Footnote]
    public var importedAt: Date
    /// Cover image relative to the paper folder (an EPUB's own cover, or one the app rendered).
    /// nil until one exists; older paper.json files decode without it.
    public var coverImagePath: String?
    /// User's choice of shelf; wins over the automatic classification. Older paper.json decodes nil.
    public var shelfOverride: Shelf?
    /// Library topics (automatic or user-edited). Older paper.json decodes nil. Travels with the paper
    /// through the sync folder like `shelfOverride`.
    public var topics: TopicAssignment?
    /// When the document was written or published (arXiv month, PDF or EPUB metadata).
    /// Older paper.json decodes nil; the library fills it in from the original file.
    public var documentDate: PaperDate?

    public init(id: UUID = UUID(), title: String, authors: [String] = [], arxivID: String? = nil,
                source: ImportSource, blocks: [Block] = [], footnotes: [Footnote] = [], importedAt: Date = .now) {
        self.id = id; self.title = title; self.authors = authors; self.arxivID = arxivID
        self.source = source; self.blocks = blocks; self.footnotes = footnotes; self.importedAt = importedAt
    }
}

/// Library shelf a document is shown on.
public enum Shelf: String, Codable, Sendable, Hashable, CaseIterable {
    case paper
    case book
}

extension Paper {
    /// Rough word count from the text blocks (about 5.7 characters per word, spaces included).
    /// Cheap enough for list rendering: it only walks paragraphs, lists and headings.
    public var approximateWordCount: Int {
        var chars = 0
        for block in blocks {
            switch block.kind {
            case .paragraph(let inlines):
                for inline in inlines { chars += inline.displayText.utf8.count }
            case .list(_, let items):
                for item in items { for inline in item { chars += inline.displayText.utf8.count } }
            case .heading(_, _, let text):
                chars += text.utf8.count
            default:
                break
            }
        }
        return chars * 10 / 57
    }

    /// Where the library files this document. The override wins; EPUBs are books, arXiv HTML is a paper,
    /// and a PDF is a book when it has no abstract and is long (over ~25k words), or is very long (over ~60k words).
    public var shelf: Shelf {
        if let shelfOverride { return shelfOverride }
        switch source {
        case .epub: return .book
        case .arxivHTML: return .paper
        case .pdfOnDevice:
            // Cheap early exit: a short paper never reaches the word thresholds.
            if blocks.count < 250 { return .paper }
            let words = approximateWordCount
            if words > 60_000 { return .book }
            let hasAbstract = blocks.contains { $0.role == .abstract }
            return (!hasAbstract && words > 25_000) ? .book : .paper
        }
    }
}

public enum ImportSource: String, Codable, Sendable, Hashable {
    case arxivHTML
    case pdfOnDevice
    case epub
}

/// What part of the paper a block belongs to. Speech settings use this to skip parts.
public enum BlockRole: String, Codable, Sendable, Hashable {
    case front          // title block, author list, affiliations
    case abstract
    case body
    case acknowledgements
    case references
    case appendix
}

public struct Block: Codable, Sendable, Identifiable, Hashable {
    /// Stable within one paper, e.g. "b42". Used for highlight + resume position.
    public var id: String
    public var kind: BlockKind
    public var role: BlockRole
    /// 0-based source PDF page, when known (for the "show original page" button).
    public var pageIndex: Int?

    public init(id: String, kind: BlockKind, role: BlockRole = .body, pageIndex: Int? = nil) {
        self.id = id; self.kind = kind; self.role = role; self.pageIndex = pageIndex
    }
}

public enum BlockKind: Codable, Sendable, Hashable {
    /// level 1 = section, 2 = subsection, 3 = subsubsection/paragraph heading. `number` like "3.2".
    case heading(level: Int, number: String?, text: String)
    case paragraph([Inline])
    case list(ordered: Bool, items: [[Inline]])
    case equation(Equation)
    case table(Table)
    case figure(Figure)
    /// Code listing / algorithm, shown monospaced.
    case code(caption: [Inline]?, text: String)
    /// One bibliography entry.
    case reference(label: String?, content: [Inline])
}

public struct InlineStyle: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let italic = InlineStyle(rawValue: 1 << 0)
    public static let bold = InlineStyle(rawValue: 1 << 1)
    public static let monospace = InlineStyle(rawValue: 1 << 2)
    public static let smallCaps = InlineStyle(rawValue: 1 << 3)
    public static let superscript = InlineStyle(rawValue: 1 << 4)
    public static let subscript_ = InlineStyle(rawValue: 1 << 5)
}

public enum Inline: Codable, Sendable, Hashable {
    case text(String, style: InlineStyle = [])
    /// Inline math as LaTeX (no surrounding $). `fallbackText` = plain/Unicode rendering (also used when LaTeX unknown).
    case math(latex: String?, fallbackText: String)
    /// Citation as displayed, e.g. "[12]" or "Hong, Lee, and Thorne 2024". `keys` = bibliography ids if known.
    case citation(display: String, keys: [String])
    /// Cross reference to figure/table/equation/section, e.g. "Figure 1", "Eq. (3)".
    case crossRef(display: String, targetBlockID: String?)
    case footnoteRef(footnoteID: String, mark: String)
    case link(text: String, url: String)
}

public struct Equation: Codable, Sendable, Hashable {
    public var latex: String?
    /// e.g. "(1)"
    public var number: String?
    /// Relative path of a cropped image (PDF path, or when LaTeX is missing).
    public var imagePath: String?
    /// Raw extracted text, last-resort for speech.
    public var rawText: String?
    /// Id of the recognizer that produced `latex` after import (PDF equations). Nil when the LaTeX came from the source.
    public var latexSource: String?
    /// Ids of recognizers that already tried this equation and were rejected or found nothing, so launches do not retry them.
    /// Both new fields decode as nil from older paper.json files.
    public var latexAttempts: [String]?
    public init(latex: String? = nil, number: String? = nil, imagePath: String? = nil, rawText: String? = nil,
                latexSource: String? = nil, latexAttempts: [String]? = nil) {
        self.latex = latex; self.number = number; self.imagePath = imagePath; self.rawText = rawText
        self.latexSource = latexSource; self.latexAttempts = latexAttempts
    }
}

public struct TableCell: Codable, Sendable, Hashable {
    public var content: [Inline]
    public var isHeader: Bool
    public var colSpan: Int
    public var rowSpan: Int
    public init(content: [Inline], isHeader: Bool = false, colSpan: Int = 1, rowSpan: Int = 1) {
        self.content = content; self.isHeader = isHeader; self.colSpan = colSpan; self.rowSpan = rowSpan
    }
}

public struct Table: Codable, Sendable, Hashable {
    /// e.g. "Table 1"
    public var label: String?
    public var caption: [Inline]
    /// Rows top to bottom. Header rows come first; `headerRowCount` says how many.
    public var rows: [[TableCell]]
    public var headerRowCount: Int
    /// Table footnotes ("¹ Scores are averaged over three runs…").
    public var notes: [[Inline]]
    /// Fallback image of the whole table when cells could not be recovered.
    public var imagePath: String?
    public init(label: String? = nil, caption: [Inline] = [], rows: [[TableCell]] = [], headerRowCount: Int = 0,
                notes: [[Inline]] = [], imagePath: String? = nil) {
        self.label = label; self.caption = caption; self.rows = rows; self.headerRowCount = headerRowCount
        self.notes = notes; self.imagePath = imagePath
    }
}

public struct Figure: Codable, Sendable, Hashable {
    /// e.g. "Figure 1"
    public var label: String?
    public var caption: [Inline]
    /// Relative image paths (sub-figures possible).
    public var imagePaths: [String]
    public init(label: String? = nil, caption: [Inline] = [], imagePaths: [String] = []) {
        self.label = label; self.caption = caption; self.imagePaths = imagePaths
    }
}

public struct Footnote: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var mark: String
    public var content: [Inline]
    public init(id: String, mark: String, content: [Inline]) { self.id = id; self.mark = mark; self.content = content }
}

// MARK: - Plain text helpers (shared contract for highlight offsets)

extension Inline {
    /// Text the reader shows for this inline, as a plain string.
    /// Highlight offsets (`TextPosition.offset`) count `Character`s in this string.
    public var displayText: String {
        switch self {
        case .text(let s, _): return s
        case .math(_, let fallback): return fallback
        case .citation(let d, _): return d
        case .crossRef(let d, _): return d
        case .footnoteRef(_, let mark): return mark
        case .link(let t, _): return t
        }
    }
}

extension Array where Element == Inline {
    public var displayText: String { map(\.displayText).joined() }
}

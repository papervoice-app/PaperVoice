import Foundation
import NeuralTTS
import PaperModel
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension UTType {
    static let papervoicePaper = UTType(exportedAs: "local.papervoice.paper")
    static let epubBook = UTType("org.idpf.epub-container") ?? UTType(filenameExtension: "epub") ?? .data
}

struct PaperCollection: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var paperIDs: [UUID]

    init(id: UUID = UUID(), name: String, paperIDs: [UUID] = []) {
        self.id = id
        self.name = name
        self.paperIDs = paperIDs
    }
}

struct PaperTombstone: Codable, Hashable, Sendable {
    var id: UUID
    var at: Date
}

struct LibraryMetadata: Codable, Equatable, Sendable {
    var collections: [PaperCollection]
    var deleted: [PaperTombstone]
    var lastOpened: [String: Date]?
    var utteranceCounts: [String: Int]?
    /// Estimated speech time of each paper at normal speed.
    var listeningSeconds: [String: Double]?

    init(
        collections: [PaperCollection] = [],
        deleted: [PaperTombstone] = [],
        lastOpened: [String: Date]? = nil,
        utteranceCounts: [String: Int]? = nil,
        listeningSeconds: [String: Double]? = nil
    ) {
        self.collections = collections
        self.deleted = deleted
        self.lastOpened = lastOpened
        self.utteranceCounts = utteranceCounts
        self.listeningSeconds = listeningSeconds
    }
}

enum LibrarySortOrder: String, CaseIterable, Identifiable {
    case recentlyOpened
    case recentlyAdded
    case title

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .recentlyOpened: "Recently Opened"
        case .recentlyAdded: "Recently Added"
        case .title: "Title"
        }
    }
}

enum LibraryLayoutMode: String, CaseIterable, Codable, Identifiable {
    case grid
    case list

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .grid: "Grid"
        case .list: "List"
        }
    }

    var systemImage: String {
        switch self {
        case .grid: "square.grid.2x2"
        case .list: "list.bullet"
        }
    }
}

enum ImportItemStatus: Equatable, Sendable {
    case queued
    case inProgress(ImportPhase)
    case succeeded(paperID: UUID, title: String)
    case failed(String)
}

struct ImportQueueItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let fileName: String
    var status: ImportItemStatus

    init(id: UUID = UUID(), fileName: String, status: ImportItemStatus = .queued) {
        self.id = id
        self.fileName = fileName
        self.status = status
    }
}

/// Reader page themes, modelled on Apple Books: Auto follows the system (white by day, black at night),
/// plus fixed White, Sepia, Gray and Black pages.
enum ReaderTheme: String, CaseIterable, Codable, Identifiable {
    case auto
    case white
    case sepia
    case gray
    case black

    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "light": self = .white
        case "dark": self = .black
        default: self = ReaderTheme(rawValue: raw) ?? .auto
        }
    }

    var displayName: String {
        switch self {
        case .auto: "Auto"
        case .white: "White"
        case .sepia: "Sepia"
        case .gray: "Gray"
        case .black: "Black"
        }
    }

    /// Chrome (bars, sheets, menus, system text) scheme for the reader. Auto leaves the system in charge.
    var readerColorScheme: ColorScheme? {
        switch self {
        case .auto: nil
        case .white, .sepia: .light
        case .gray, .black: .dark
        }
    }

    /// The theme actually shown. Auto with Dim Light on drops to Gray (light mode) or Black (dark mode)
    /// once the screen is dim enough; `isDim` carries the hysteresis state.
    func resolved(dimLight: Bool, isDim: Bool, systemScheme: ColorScheme) -> ReaderTheme {
        guard self == .auto, dimLight, isDim else { return self }
        return systemScheme == .dark ? .black : .gray
    }

    /// Brightness thresholds with hysteresis: enter below `enter`, leave above `leave`.
    static func dimThresholds(for scheme: ColorScheme) -> (enter: CGFloat, leave: CGFloat) {
        scheme == .dark ? (0.15, 0.20) : (0.25, 0.30)
    }

    // MARK: Palette

    private struct Palette {
        var background: UIColor
        var secondaryBackground: UIColor
        var text: UIColor
        var muted: UIColor
        var accent: UIColor
        var separator: UIColor
        /// Spoken-sentence highlight (the text being read aloud).
        var spoken: UIColor
        var blockTint: UIColor
        var searchMatch: UIColor
        var searchCurrent: UIColor
    }

    private static func hex(_ value: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: alpha
        )
    }

    private static let whitePalette = Palette(
        background: hex(0xFFFFFF),
        secondaryBackground: hex(0xF2F2F7),
        text: hex(0x000000),
        muted: hex(0x6C6C70),
        accent: hex(0x007AFF),
        separator: hex(0x3C3C43, alpha: 0.29),
        spoken: hex(0xFFCC00, alpha: 0.38),
        blockTint: hex(0x007AFF, alpha: 0.08),
        searchMatch: hex(0xFFCC00, alpha: 0.35),
        searchCurrent: hex(0xFF9500, alpha: 0.55)
    )

    private static let sepiaPalette = Palette(
        background: hex(0xF8F1E3),
        secondaryBackground: hex(0xEDE3CC),
        text: hex(0x3B2F22),
        muted: hex(0x7A6A55),
        accent: hex(0x9A5B1C),
        separator: hex(0x5B4636, alpha: 0.25),
        spoken: hex(0xE0A030, alpha: 0.38),
        blockTint: hex(0x9A5B1C, alpha: 0.10),
        searchMatch: hex(0xE0A030, alpha: 0.35),
        searchCurrent: hex(0xD2691E, alpha: 0.50)
    )

    private static let grayPalette = Palette(
        background: hex(0x4A4A4D),
        secondaryBackground: hex(0x3A3A3C),
        text: hex(0xEDEDF0),
        muted: hex(0xB4B4BA),
        accent: hex(0x8EC5FF),
        separator: hex(0xFFFFFF, alpha: 0.22),
        spoken: hex(0xFFD60A, alpha: 0.34),
        blockTint: hex(0x8EC5FF, alpha: 0.14),
        searchMatch: hex(0xFFD60A, alpha: 0.32),
        searchCurrent: hex(0xFF9F0A, alpha: 0.60)
    )

    private static let blackPalette = Palette(
        background: hex(0x000000),
        secondaryBackground: hex(0x1C1C1E),
        text: hex(0xE5E5EA),
        muted: hex(0x98989F),
        accent: hex(0x4DA3FF),
        separator: hex(0xFFFFFF, alpha: 0.20),
        spoken: hex(0xFFD60A, alpha: 0.30),
        blockTint: hex(0x4DA3FF, alpha: 0.16),
        searchMatch: hex(0xFFD60A, alpha: 0.30),
        searchCurrent: hex(0xFF9F0A, alpha: 0.58)
    )

    private static func dynamic(_ light: UIColor, _ dark: UIColor) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? dark : light }
    }

    private static let autoPalette = Palette(
        background: dynamic(whitePalette.background, blackPalette.background),
        secondaryBackground: dynamic(whitePalette.secondaryBackground, blackPalette.secondaryBackground),
        text: dynamic(whitePalette.text, blackPalette.text),
        muted: dynamic(whitePalette.muted, blackPalette.muted),
        accent: dynamic(whitePalette.accent, blackPalette.accent),
        separator: dynamic(whitePalette.separator, blackPalette.separator),
        spoken: dynamic(whitePalette.spoken, blackPalette.spoken),
        blockTint: dynamic(whitePalette.blockTint, blackPalette.blockTint),
        searchMatch: dynamic(whitePalette.searchMatch, blackPalette.searchMatch),
        searchCurrent: dynamic(whitePalette.searchCurrent, blackPalette.searchCurrent)
    )

    private var palette: Palette {
        switch self {
        case .auto: Self.autoPalette
        case .white: Self.whitePalette
        case .sepia: Self.sepiaPalette
        case .gray: Self.grayPalette
        case .black: Self.blackPalette
        }
    }

    // MARK: SwiftUI colours

    var backgroundColor: Color { Color(uiColor: palette.background) }
    var secondaryBackgroundColor: Color { Color(uiColor: palette.secondaryBackground) }
    var textColor: Color { Color(uiColor: palette.text) }
    var mutedTextColor: Color { Color(uiColor: palette.muted) }
    /// Links, cross-references and the reader's tint.
    var accentColor: Color { Color(uiColor: palette.accent) }
    var separatorColor: Color { Color(uiColor: palette.separator) }
    var highlightBackgroundColor: Color { Color(uiColor: palette.spoken) }
    var blockHighlightBackgroundColor: Color { Color(uiColor: palette.blockTint) }
    var searchMatchColor: Color { Color(uiColor: palette.searchMatch) }
    var searchCurrentMatchColor: Color { Color(uiColor: palette.searchCurrent) }

    // MARK: UIKit colours

    var uiTextColor: UIColor { palette.text }
    var uiMutedTextColor: UIColor { palette.muted }
    var uiAccentColor: UIColor { palette.accent }
    var uiHighlightColor: UIColor { palette.spoken }
    var uiSearchMatchColor: UIColor { palette.searchMatch }
    var uiSearchCurrentMatchColor: UIColor { palette.searchCurrent }

}

struct ReaderPreferences: Codable, Equatable {
    var theme: ReaderTheme = .auto
    var fontSize: Double = 19.0
    var lineSpacing: Double = 7.0
    var showSummaries: Bool = true
    var focusMode: Bool = false
    /// With Auto theme: switch to Gray (light) or Black (dark) when the screen is dim. Off by default.
    var dimLight: Bool = false

    init(
        theme: ReaderTheme = .auto,
        fontSize: Double = 19.0,
        lineSpacing: Double = 7.0,
        showSummaries: Bool = true,
        focusMode: Bool = false,
        dimLight: Bool = false
    ) {
        self.dimLight = dimLight
        self.theme = theme
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.showSummaries = showSummaries
        self.focusMode = focusMode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ReaderPreferences()
        theme = (try? container.decodeIfPresent(ReaderTheme.self, forKey: .theme)) ?? defaults.theme
        fontSize = try container.decodeIfPresent(Double.self, forKey: .fontSize) ?? defaults.fontSize
        lineSpacing = try container.decodeIfPresent(Double.self, forKey: .lineSpacing) ?? defaults.lineSpacing
        showSummaries = try container.decodeIfPresent(Bool.self, forKey: .showSummaries) ?? defaults.showSummaries
        focusMode = try container.decodeIfPresent(Bool.self, forKey: .focusMode) ?? defaults.focusMode
        dimLight = try container.decodeIfPresent(Bool.self, forKey: .dimLight) ?? defaults.dimLight
    }
}

struct PlaybackProgress: Codable, Equatable, Sendable {
    var utteranceID: Int
    var updatedAt: Date
}

typealias VoiceEngineChoice = NeuralTTS.VoiceEngineChoice

enum ImportPhase: Equatable, Sendable {
    case copyingPDF
    case tryingArxiv
    case fallingBackToPDF
    case saving

    var description: String {
        switch self {
        case .copyingPDF: "Copying PDF..."
        case .tryingArxiv: "Checking arXiv HTML..."
        case .fallingBackToPDF: "Extracting layout from PDF..."
        case .saving: "Saving paper..."
        }
    }
}

struct ActiveImportStatus: Identifiable, Equatable, Sendable {
    let id = UUID()
    let fileName: String
    var phase: ImportPhase
}

struct OutlineEntry: Identifiable, Hashable {
    let id: String
    let level: Int
    let number: String?
    let text: String
    let pageIndex: Int?
}

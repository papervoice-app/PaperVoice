import Foundation
import SwiftUI

enum PaperVoiceReaderCommand: String, Sendable {
    case togglePlayPause
    case previousSentence
    case nextSentence
    case previousSection
    case nextSection
    case increaseTextSize
    case decreaseTextSize
    case dismissSheet
}

extension Notification.Name {
    static let paperVoiceReaderCommand = Notification.Name("local.papervoice.readerCommand")
}

struct WindowCommandActions {
    var openImporter: () -> Void
    var focusSearch: (() -> Void)?
    var setLayoutMode: ((LibraryLayoutMode) -> Void)?
    var currentLayoutMode: LibraryLayoutMode?
    var hasActiveSheet: Bool = false
    var dismissActiveSheet: (() -> Bool)?
    var openSelectedInNewWindow: (() -> Void)?
}

struct ReaderCommandActions {
    var togglePlayPause: (() -> Void)?
    var previousSentence: (() -> Void)?
    var nextSentence: (() -> Void)?
    var previousSection: (() -> Void)?
    var nextSection: (() -> Void)?
    var toggleFindInPaper: (() -> Void)?
    var highlightCurrentSentence: (() -> Void)?
    var toggleOriginalPDF: (() -> Void)?
    var dismissSheet: (() -> Bool)?
    var showContents: (() -> Void)?
    var toggleAsk: (() -> Void)?
    var toggleNotes: (() -> Void)?
    var showPaperInfo: (() -> Void)?
    var showSimilarPapers: (() -> Void)?
}

private struct WindowCommandActionsKey: FocusedValueKey {
    typealias Value = WindowCommandActions
}

private struct ReaderCommandActionsKey: FocusedValueKey {
    typealias Value = ReaderCommandActions
}

extension FocusedValues {
    var windowCommandActions: WindowCommandActions? {
        get { self[WindowCommandActionsKey.self] }
        set { self[WindowCommandActionsKey.self] = newValue }
    }

    var readerCommandActions: ReaderCommandActions? {
        get { self[ReaderCommandActionsKey.self] }
        set { self[ReaderCommandActionsKey.self] = newValue }
    }
}

struct PaperVoiceCommands: Commands {
    var engineManager: SpeechEngineManager
    var playback: PlaybackController

    @FocusedValue(\.windowCommandActions) private var windowActions
    @FocusedValue(\.readerCommandActions) private var readerActions
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Import Documents…", systemImage: "square.and.arrow.down") {
                windowActions?.openImporter()
            }
            .keyboardShortcut("o", modifiers: .command)
            .disabled(windowActions == nil)

            #if targetEnvironment(macCatalyst)
            Button("Add from Link…", systemImage: "link") {
                // The library view opens its Add from Link sheet when it sees pending (empty) link text.
                LinkImportService.shared.pendingLinkText = ""
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(windowActions == nil)
            #endif

            // ⌘F searches what is on screen: the open paper, or else the library.
            if let findInPaper = readerActions?.toggleFindInPaper {
                Button("Find in Paper", systemImage: "magnifyingglass", action: findInPaper)
                    .keyboardShortcut("f", modifiers: .command)
                Button("Search Library", systemImage: "books.vertical") { windowActions?.focusSearch?() }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                    .disabled(windowActions?.focusSearch == nil)
            } else {
                Button("Search Library", systemImage: "magnifyingglass") { windowActions?.focusSearch?() }
                    .keyboardShortcut("f", modifiers: .command)
                    .disabled(windowActions?.focusSearch == nil)
            }

            if let openInWindow = windowActions?.openSelectedInNewWindow {
                Button("Open in New Window", systemImage: "macwindow.badge.plus") {
                    openInWindow()
                }
            }
        }

        #if targetEnvironment(macCatalyst)
        // Merge into the system View menu instead of adding a second "View" menu.
        CommandGroup(before: .toolbar) { viewMenuItems }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { MacSettingsWindow.open(using: openWindow) }
                .keyboardShortcut(",", modifiers: .command)
        }
        #else
        CommandMenu("View") { viewMenuItems }
        #endif
        paperMenu
        playbackMenu
    }

    /// Everything that acts on the open paper.
    private var paperMenu: some Commands {
        CommandMenu("Paper") {
            Button("Contents", systemImage: "list.bullet.indent") { readerActions?.showContents?() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(readerActions?.showContents == nil)
            Button("Ask", systemImage: "sparkles") { readerActions?.toggleAsk?() }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(readerActions?.toggleAsk == nil)
            Button("Notes", systemImage: "note.text") { readerActions?.toggleNotes?() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(readerActions?.toggleNotes == nil)

            Divider()

            Button("Highlight Current Sentence", systemImage: "highlighter") {
                readerActions?.highlightCurrentSentence?()
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(readerActions?.highlightCurrentSentence == nil || playback.currentUtterance == nil)
            Button("Toggle Original PDF", systemImage: "doc.richtext") {
                readerActions?.toggleOriginalPDF?()
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(readerActions?.toggleOriginalPDF == nil)

            Divider()

            Button("Similar Papers", systemImage: "sparkles.rectangle.stack") { readerActions?.showSimilarPapers?() }
                .disabled(readerActions?.showSimilarPapers == nil)
            Button("Paper Info", systemImage: "info.circle") { readerActions?.showPaperInfo?() }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(readerActions?.showPaperInfo == nil)
        }
    }

    @ViewBuilder
    private var viewMenuItems: some View {
            Button("Grid View", systemImage: "square.grid.2x2") {
                windowActions?.setLayoutMode?(.grid)
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(windowActions?.setLayoutMode == nil)

            Button("List View", systemImage: "list.bullet") {
                windowActions?.setLayoutMode?(.list)
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(windowActions?.setLayoutMode == nil)

            Divider()

            Button("Increase Text Size", systemImage: "textformat.size.larger") {
                adjustTextSize(delta: 1)
                postReaderCommand(.increaseTextSize)
            }
            .keyboardShortcut("+", modifiers: .command)

            Button("Decrease Text Size", systemImage: "textformat.size.smaller") {
                adjustTextSize(delta: -1)
                postReaderCommand(.decreaseTextSize)
            }
            .keyboardShortcut("-", modifiers: .command)

            if windowActions?.hasActiveSheet == true || readerActions?.dismissSheet != nil {
                Divider()
                Button("Close Sheet", systemImage: "xmark") {
                    let handledByWindow = windowActions?.dismissActiveSheet?() ?? false
                    let handledByReader = readerActions?.dismissSheet?() ?? false
                    if !handledByWindow && !handledByReader {
                        postReaderCommand(.dismissSheet)
                    }
                }
                .keyboardShortcut(.escape, modifiers: [])
            }
    }

    @CommandsBuilder
    private var playbackMenu: some Commands {
        CommandMenu("Playback") {
            Button(
                playback.isPlaying ? "Pause" : "Play",
                systemImage: playback.isPlaying ? "pause.fill" : "play.fill"
            ) {
                if let custom = readerActions?.togglePlayPause {
                    custom()
                } else {
                    playback.togglePlayPause()
                }
                postReaderCommand(.togglePlayPause)
            }
            #if targetEnvironment(macCatalyst)
            // A bare Space would be swallowed from text fields (search, notes, find bar). Option-Space
            // never types anything useful, so it stays free for the menu on the Mac.
            .keyboardShortcut(.space, modifiers: .option)
            #else
            .keyboardShortcut(.space, modifiers: [])
            #endif
            .disabled(playback.utterances.isEmpty || playback.isBuildingScript)

            Divider()

            Button("Previous Sentence", systemImage: "backward.fill") {
                if let custom = readerActions?.previousSentence {
                    custom()
                } else {
                    playback.previousSentence()
                }
                postReaderCommand(.previousSentence)
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            .disabled(playback.utterances.isEmpty)

            Button("Next Sentence", systemImage: "forward.fill") {
                if let custom = readerActions?.nextSentence {
                    custom()
                } else {
                    playback.nextSentence()
                }
                postReaderCommand(.nextSentence)
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            .disabled(playback.utterances.isEmpty)

            Divider()

            Button("Slower", systemImage: "tortoise.fill") {
                playback.speed = max(0.75, playback.speed - 0.25)
            }
            .keyboardShortcut("-", modifiers: [.command, .option])
            .disabled(playback.utterances.isEmpty || playback.speed <= 0.75)

            Button("Faster", systemImage: "hare.fill") {
                playback.speed = min(2.5, playback.speed + 0.25)
            }
            .keyboardShortcut("=", modifiers: [.command, .option])
            .disabled(playback.utterances.isEmpty || playback.speed >= 2.5)

            Divider()

            Button("Previous Section", systemImage: "backward.end.fill") {
                if let custom = readerActions?.previousSection {
                    custom()
                } else {
                    playback.previousSection()
                }
                postReaderCommand(.previousSection)
            }
            .keyboardShortcut("[", modifiers: [.command, .shift])
            .disabled(playback.utterances.isEmpty)

            Button("Next Section", systemImage: "forward.end.fill") {
                if let custom = readerActions?.nextSection {
                    custom()
                } else {
                    playback.nextSection()
                }
                postReaderCommand(.nextSection)
            }
            .keyboardShortcut("]", modifiers: [.command, .shift])
            .disabled(playback.utterances.isEmpty)

            Divider()

            SleepTimerMenu(playback: playback)
        }
    }

    @MainActor
    private func adjustTextSize(delta: Double) {
        let current = engineManager.readerPreferences.fontSize
        let updated = min(max(current + delta, 14), 28)
        engineManager.readerPreferences.fontSize = updated
    }

    @MainActor
    private func postReaderCommand(_ command: PaperVoiceReaderCommand) {
        NotificationCenter.default.post(name: .paperVoiceReaderCommand, object: command)
    }
}

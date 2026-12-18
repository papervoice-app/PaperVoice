import Foundation
import PaperModel

enum LibraryFilter: Hashable, Sendable {
    case continueReading
    case all
    case papers
    case books
    case finished
    case collection(UUID)

    var collectionID: UUID? {
        if case .collection(let id) = self { return id }
        return nil
    }

    var showsContinueShelf: Bool {
        self == .all
    }
}

enum SidebarDestination: Hashable, Identifiable, Sendable {
    case continueReading
    case all
    case papers
    case books
    case finished
    case collection(UUID)
    case highlightsAndNotes
    case topic([String])

    var id: String {
        switch self {
        case .continueReading: "library.continue"
        case .all: "library.all"
        case .papers: "library.papers"
        case .books: "library.books"
        case .finished: "library.finished"
        case .collection(let uuid): "collection.\(uuid.uuidString)"
        case .highlightsAndNotes: "notes.highlights"
        case .topic(let path): "topic.\(path.joined(separator: "/"))"
        }
    }

    var libraryFilter: LibraryFilter? {
        switch self {
        case .continueReading: .continueReading
        case .all: .all
        case .papers: .papers
        case .books: .books
        case .finished: .finished
        case .collection(let id): .collection(id)
        case .highlightsAndNotes, .topic: nil
        }
    }

    var title: String {
        switch self {
        case .continueReading: "Continue Reading"
        case .all: "All Items"
        case .papers: "Papers"
        case .books: "Books"
        case .finished: "Finished"
        case .collection: "Collection"
        case .highlightsAndNotes: "Notes"
        case .topic(let path): path.last ?? "Topics"
        }
    }

    var systemImage: String {
        switch self {
        case .continueReading: "play.circle"
        case .all: "books.vertical"
        case .papers: "doc.text"
        case .books: "book.closed"
        case .finished: "checkmark.circle"
        case .collection: "folder"
        case .highlightsAndNotes: "note.text"
        case .topic: "square.stack.3d.up"
        }
    }

    static let librarySections: [SidebarDestination] = [
        .continueReading,
        .all,
        .papers,
        .books,
        .finished,
        .highlightsAndNotes
    ]
}

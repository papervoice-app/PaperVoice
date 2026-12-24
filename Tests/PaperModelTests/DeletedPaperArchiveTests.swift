import Foundation
import Testing
@testable import PaperModel

@Suite struct DeletedPaperArchiveTests {
    private let base: URL
    private let archive: DeletedPaperArchive
    private let id = UUID()

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        archive = DeletedPaperArchive(root: base.appendingPathComponent("Deleted", isDirectory: true))
    }

    private var live: URL { base.appendingPathComponent("Papers/\(id.uuidString)", isDirectory: true) }

    private func makePaper() throws {
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try Data("paper".utf8).write(to: live.appendingPathComponent("paper.json"))
        try Data("notes".utf8).write(to: live.appendingPathComponent("annotations.json"))
    }

    @Test func deletingAndRestoringKeepsEveryFileAndTheLibraryState() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try makePaper()
        let collection = UUID()
        try archive.add(DeletedPaper(id: id, title: "A", collectionIDs: [collection], utteranceCount: 7), from: live)
        #expect(!FileManager.default.fileExists(atPath: live.path))
        #expect(archive.papers().map(\.id) == [id])

        let restored = try archive.restore(id, to: live)
        #expect(restored.collectionIDs == [collection])
        #expect(restored.utteranceCount == 7)
        #expect(try String(contentsOf: live.appendingPathComponent("annotations.json"), encoding: .utf8) == "notes")
        #expect(!FileManager.default.fileExists(atPath: live.appendingPathComponent("deleted.json").path))
        #expect(archive.papers().isEmpty)
    }

    @Test func anImmediateRestoreIsStillNewerThanTheDeletionForSync() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try makePaper()
        let now = Date.now
        try archive.add(DeletedPaper(id: id, title: "A", deletedAt: now), from: live)
        try archive.restore(id, to: live, now: now)
        let path = live.appendingPathComponent("paper.json").path
        let modified = try #require(FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
        #expect(modified > now.addingTimeInterval(2))
    }

    @Test func aRestoreNeverOverwritesAnExistingPaper() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try makePaper()
        try archive.add(DeletedPaper(id: id, title: "A"), from: live)
        try makePaper()
        #expect(throws: (any Error).self) { try archive.restore(id, to: live) }
        #expect(archive.papers().map(\.id) == [id])
    }

    @Test func onlyExpiredPapersAreRemoved() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try makePaper()
        let deletedAt = Date.now
        try archive.add(DeletedPaper(id: id, title: "A", deletedAt: deletedAt), from: live)
        #expect(archive.papers()[0].daysLeft(now: deletedAt) == 30)
        archive.removeExpired(now: deletedAt.addingTimeInterval(29.5 * 86400))
        #expect(archive.papers().count == 1)
        archive.removeExpired(now: deletedAt.addingTimeInterval(30 * 86400))
        #expect(archive.papers().isEmpty)
    }
}

import Foundation

/// A deleted paper that can still be brought back.
public struct DeletedPaper: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var authors: [String]
    public var deletedAt: Date
    /// Library state kept outside the paper's folder, put back on restore.
    public var collectionIDs: [UUID]
    public var lastOpened: Date?
    public var utteranceCount: Int?

    public init(
        id: UUID,
        title: String,
        authors: [String] = [],
        deletedAt: Date = .now,
        collectionIDs: [UUID] = [],
        lastOpened: Date? = nil,
        utteranceCount: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.authors = authors
        self.deletedAt = deletedAt
        self.collectionIDs = collectionIDs
        self.lastOpened = lastOpened
        self.utteranceCount = utteranceCount
    }

    /// Whole days until the paper is removed for good, never below zero.
    public func daysLeft(now: Date = .now, retentionDays: Int = DeletedPaperArchive.retentionDays) -> Int {
        let expiry = deletedAt.addingTimeInterval(Double(retentionDays) * 86400)
        return max(0, Int((expiry.timeIntervalSince(now) / 86400).rounded(.up)))
    }
}

/// Holds the folders of deleted papers (original file, highlights, notes, progress) for 30 days.
///
/// Each folder is moved whole, with a `deleted.json` record written into it first. A move on one volume is
/// atomic, so a crash leaves the paper either in the library or here, never in neither place.
public struct DeletedPaperArchive: Sendable {
    public static let retentionDays = 30
    static let recordName = "deleted.json"

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    private func folder(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    public func add(_ paper: DeletedPaper, from paperDirectory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let record = paperDirectory.appendingPathComponent(Self.recordName)
        try JSONEncoder().encode(paper).write(to: record, options: .atomic)
        do {
            let destination = folder(for: paper.id)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: paperDirectory, to: destination)
        } catch {
            try? fm.removeItem(at: record)
            throw error
        }
    }

    /// Deleted papers, most recent first.
    public func papers() -> [DeletedPaper] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(Self.recordName)) else { return nil }
            return try? JSONDecoder().decode(DeletedPaper.self, from: data)
        }
        .sorted { $0.deletedAt > $1.deletedAt }
    }

    /// Moves a paper back to `paperDirectory` and returns its record.
    ///
    /// Sync drops a deletion only when paper.json is more than two seconds newer than it, so the file's
    /// date is moved past the deletion. Without that, the next sync would delete the restored paper again.
    @discardableResult
    public func restore(_ id: UUID, to paperDirectory: URL, now: Date = .now) throws -> DeletedPaper {
        let fm = FileManager.default
        let source = folder(for: id)
        let record = source.appendingPathComponent(Self.recordName)
        let paper = try JSONDecoder().decode(DeletedPaper.self, from: Data(contentsOf: record))
        let modified = max(now, paper.deletedAt.addingTimeInterval(5))
        try fm.setAttributes(
            [.modificationDate: modified],
            ofItemAtPath: source.appendingPathComponent("paper.json").path
        )
        try fm.moveItem(at: source, to: paperDirectory)
        try? fm.removeItem(at: paperDirectory.appendingPathComponent(Self.recordName))
        return paper
    }

    public func remove(_ id: UUID) throws {
        try FileManager.default.removeItem(at: folder(for: id))
    }

    /// Removes papers deleted more than `retentionDays` ago.
    public func removeExpired(now: Date = .now) {
        for paper in papers() where paper.daysLeft(now: now) == 0 {
            try? remove(paper.id)
        }
    }
}

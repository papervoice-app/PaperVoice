import ArxivImport
import CoreTransferable
import EPUBImport
import EquationRecovery
import Foundation
import Observation
import PDFImport
import PDFKit
import PaperModel
import UniformTypeIdentifiers

struct PaperPackageTransferable: Transferable {
    let paper: Paper
    let paperDirectory: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .papervoicePaper) { item in
            let safeName = LibraryStore.sanitizedFileName(item.paper.title)
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(safeName)_\(item.paper.id.uuidString.prefix(8)).papervoice")
            try? FileManager.default.removeItem(at: tempURL)
            try ZipArchive.createZip(from: item.paperDirectory, to: tempURL)
            return SentTransferredFile(tempURL)
        }
    }
}

@Observable
@MainActor
final class LibraryStore {
    private(set) var papers: [Paper] = []
    private(set) var progressByPaperID: [UUID: PlaybackProgress] = [:]
    private(set) var collections: [PaperCollection] = []
    private(set) var tombstones: [PaperTombstone] = []
    private(set) var lastOpenedByPaperID: [UUID: Date] = [:]
    private(set) var utteranceCountByPaperID: [UUID: Int] = [:]
    private var listeningSecondsByPaperID: [UUID: Double] = [:]
    /// Papers deleted in the last 30 days, most recent first. They live only on this device.
    private(set) var recentlyDeleted: [DeletedPaper] = []

    private(set) var importQueue: [ImportQueueItem] = []
    private(set) var activeImport: ActiveImportStatus?
    var lastError: String?

    var onLibraryMutated: (@MainActor () -> Void)?

    /// Files imported papers under topics, in the background. See `TopicService`.
    @ObservationIgnored let topicService = TopicService()

    /// Recovers LaTeX for PDF equations in the background. See `EquationLaTeXService`.
    @ObservationIgnored let equationService = EquationLaTeXService()

    let papersRootURL: URL
    @ObservationIgnored private let deletedPapers: DeletedPaperArchive

    private enum ImportJobKind {
        case pdf
        case epub
        case paperPackage
    }

    private struct PendingImportJob {
        let queueItemID: UUID
        let stagedURL: URL
        let originalFileName: String
        let kind: ImportJobKind
        /// Set for files from the Import folder. They are deleted only after their import succeeds, so an
        /// app that is killed or reinstalled mid-import picks them up again on the next launch.
        var dropFolderSource: URL? = nil
    }

    private var pendingJobs: [PendingImportJob] = []
    private var queueTask: Task<Void, Never>?

    init(papersRootURL: URL? = nil) {
        if let papersRootURL {
            self.papersRootURL = papersRootURL
            deletedPapers = DeletedPaperArchive(
                root: papersRootURL.deletingLastPathComponent()
                    .appendingPathComponent("\(papersRootURL.lastPathComponent)-RecentlyDeleted", isDirectory: true)
            )
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.papersRootURL = docs.appendingPathComponent("Papers", isDirectory: true)
            // Outside Documents, so deleted papers don't show up in the Files app.
            deletedPapers = DeletedPaperArchive(
                root: URL.applicationSupportDirectory.appendingPathComponent("RecentlyDeleted", isDirectory: true)
            )
        }
        try? FileManager.default.createDirectory(at: self.papersRootURL, withIntermediateDirectories: true)
        loadLibrary()
        deletedPapers.removeExpired()
        recentlyDeleted = deletedPapers.papers()
        topicService.attach(to: self)
        equationService.attach(to: self)
        backfillDocumentDates()
    }

    var libraryMetadataURL: URL {
        papersRootURL.appendingPathComponent("library.json")
    }

    func paperDirectory(for paperID: UUID) -> URL {
        papersRootURL.appendingPathComponent(paperID.uuidString, isDirectory: true)
    }

    func originalPDFURL(for paperID: UUID) -> URL {
        paperDirectory(for: paperID).appendingPathComponent("original.pdf")
    }

    func originalEPUBURL(for paperID: UUID) -> URL {
        paperDirectory(for: paperID).appendingPathComponent("original.epub")
    }

    func mathCacheURL(for paperID: UUID) -> URL {
        paperDirectory(for: paperID).appendingPathComponent("math_cache.json")
    }

    var isImporting: Bool {
        queueTask != nil || activeImport != nil
    }

    /// An import that was killed part-way (app closed or redeployed mid-import) leaves a paper folder
    /// with the original file and images but no paper.json. Such folders are never shown and only take
    /// space, so they are removed once they are over an hour old and no import is running.
    /// A folder whose paper.json exists but fails to decode is kept: it may come from a newer app version.
    private static func removeAbandonedImportFolder(_ dir: URL, isImporting: Bool) {
        guard !isImporting else { return }
        let fm = FileManager.default
        let attributes = try? fm.attributesOfItem(atPath: dir.path)
        let modified = attributes?[.modificationDate] as? Date ?? .distantFuture
        guard Date().timeIntervalSince(modified) > 3600 else { return }
        try? fm.removeItem(at: dir)
    }

    func loadLibrary() {
        let fm = FileManager.default
        let decoder = Self.makeDecoder()

        if let metaData = try? Data(contentsOf: libraryMetadataURL),
           let metadata = try? decoder.decode(LibraryMetadata.self, from: metaData) {
            collections = metadata.collections
            tombstones = metadata.deleted
            lastOpenedByPaperID = Self.decodeUUIDDateMap(metadata.lastOpened)
            utteranceCountByPaperID = Self.decodeUUIDIntMap(metadata.utteranceCounts)
            listeningSecondsByPaperID = Dictionary(
                uniqueKeysWithValues: (metadata.listeningSeconds ?? [:]).compactMap { key, value in
                    UUID(uuidString: key).map { ($0, value) }
                }
            )
        } else {
            collections = []
            tombstones = []
            lastOpenedByPaperID = [:]
            utteranceCountByPaperID = [:]
            listeningSecondsByPaperID = [:]
        }

        guard let entries = try? fm.contentsOfDirectory(
            at: papersRootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            papers = []
            progressByPaperID = [:]
            return
        }

        var loadedPapers: [Paper] = []
        var loadedProgress: [UUID: PlaybackProgress] = [:]

        for dir in entries {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }

            let paperURL = dir.appendingPathComponent("paper.json")
            if !fm.fileExists(atPath: paperURL.path) {
                Self.removeAbandonedImportFolder(dir, isImporting: isImporting)
                continue
            }
            guard let data = try? Data(contentsOf: paperURL),
                  let paper = try? decoder.decode(Paper.self, from: data) else {
                continue
            }
            loadedPapers.append(paper)

            let progressURL = dir.appendingPathComponent("progress.json")
            if let pData = try? Data(contentsOf: progressURL),
               let progress = try? decoder.decode(PlaybackProgress.self, from: pData) {
                loadedProgress[paper.id] = progress
            }
        }

        loadedPapers.sort { $0.importedAt > $1.importedAt }
        papers = loadedPapers
        progressByPaperID = loadedProgress
    }

    // MARK: - Multi-Import Queue (PDF, EPUB & .papervoice)

    /// `Documents/Import`, shown as "PaperVoice > Import" in the Files app and in Finder's device
    /// file-sharing pane. PDFs, EPUBs, and .papervoice packages put there are imported, then removed.
    static var importFolderURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Import", isDirectory: true)
    }

    func importFromDropFolder() {
        let fm = FileManager.default
        let folder = Self.importFolderURL
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["pdf", "epub", "papervoice"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let queued = Set(pendingJobs.compactMap { $0.dropFolderSource?.standardizedFileURL.path })
            .union(activeDropFolderSources)
        for file in files where !queued.contains(file.standardizedFileURL.path) {
            enqueueImports(urls: [file], fromDropFolder: true)
        }
    }

    /// Import-folder files whose job is running or failed this session; not enqueued again until relaunch.
    private var activeDropFolderSources: Set<String> = []

    func enqueueImports(urls: [URL], fromDropFolder: Bool = false) {
        guard !urls.isEmpty else { return }

        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("papervoice-import-queue", isDirectory: true)
        try? FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        for sourceURL in urls {
            let fileName = sourceURL.lastPathComponent
            let ext = sourceURL.pathExtension.lowercased()
            let kind: ImportJobKind = switch ext {
            case "papervoice": .paperPackage
            case "epub": .epub
            default: .pdf
            }
            let itemID = UUID()
            let stagedURL = stagingRoot.appendingPathComponent("\(itemID.uuidString)-\(fileName)")

            do {
                try Self.stageSecurityScopedFile(from: sourceURL, to: stagedURL)
                importQueue.append(ImportQueueItem(id: itemID, fileName: fileName, status: .queued))
                pendingJobs.append(PendingImportJob(
                    queueItemID: itemID,
                    stagedURL: stagedURL,
                    originalFileName: fileName,
                    kind: kind,
                    dropFolderSource: fromDropFolder ? sourceURL : nil
                ))
            } catch {
                importQueue.append(ImportQueueItem(
                    id: itemID,
                    fileName: fileName,
                    status: .failed("Could not read file: \(error.localizedDescription)")
                ))
            }
        }

        startQueueWorkerIfNeeded()
    }

    func clearFinishedQueueItems() {
        importQueue.removeAll { item in
            switch item.status {
            case .succeeded, .failed: true
            case .queued, .inProgress: false
            }
        }
    }

    func dismissQueueItem(id: UUID) {
        importQueue.removeAll { $0.id == id }
    }

    private func startQueueWorkerIfNeeded() {
        guard queueTask == nil else { return }
        queueTask = Task { [weak self] in
            guard let self else { return }
            await self.drainImportQueue()
        }
    }

    private func drainImportQueue() async {
        var anySucceeded = false

        while !pendingJobs.isEmpty {
            let job = pendingJobs.removeFirst()
            if let source = job.dropFolderSource {
                activeDropFolderSources.insert(source.standardizedFileURL.path)
            }
            defer {
                try? FileManager.default.removeItem(at: job.stagedURL)
                if let source = job.dropFolderSource,
                   let item = importQueue.first(where: { $0.id == job.queueItemID }),
                   case .succeeded = item.status {
                    try? FileManager.default.removeItem(at: source)
                    activeDropFolderSources.remove(source.standardizedFileURL.path)
                }
            }

            switch job.kind {
            case .paperPackage:
                updateQueueItem(job.queueItemID, status: .inProgress(.saving))
                activeImport = ActiveImportStatus(fileName: job.originalFileName, phase: .saving)
                do {
                    let paper = try await importPaperVoicePackage(fromStagedURL: job.stagedURL)
                    updateQueueItem(job.queueItemID, status: .succeeded(paperID: paper.id, title: paper.title))
                    topicService.paperImported(paper.id)
                    anySucceeded = true
                } catch {
                    updateQueueItem(job.queueItemID, status: .failed(Self.importErrorMessage(error)))
                }
            case .epub:
                do {
                    let paper = try await processStagedEPUB(
                        stagedURL: job.stagedURL,
                        fileName: job.originalFileName,
                        queueItemID: job.queueItemID
                    )
                    updateQueueItem(job.queueItemID, status: .succeeded(paperID: paper.id, title: paper.title))
                    topicService.paperImported(paper.id)
                    anySucceeded = true
                } catch {
                    updateQueueItem(job.queueItemID, status: .failed(Self.importErrorMessage(error)))
                }
            case .pdf:
                do {
                    let (paper, updatedExisting) = try await processStagedPDF(
                        stagedURL: job.stagedURL,
                        fileName: job.originalFileName,
                        queueItemID: job.queueItemID
                    )
                    updateQueueItem(job.queueItemID, status: .succeeded(paperID: paper.id, title: paper.title))
                    if !updatedExisting { topicService.paperImported(paper.id) }
                    equationService.paperImported(paper.id)
                    anySucceeded = true
                } catch {
                    updateQueueItem(job.queueItemID, status: .failed(Self.importErrorMessage(error)))
                }
            }
        }

        activeImport = nil
        queueTask = nil

        if anySucceeded {
            onLibraryMutated?()
        }
    }

    private func updateQueueItem(_ id: UUID, status: ImportItemStatus) {
        if let idx = importQueue.firstIndex(where: { $0.id == id }) {
            importQueue[idx].status = status
        }
    }

    /// Imports a staged PDF. When the library already holds a PDF paper with the same title (a newer
    /// build of a draft, sent again), that paper is updated in place: same id, shelf, topics and
    /// annotations, with the new original.pdf and content. Returns the paper and whether it was an update.
    private func processStagedPDF(stagedURL: URL, fileName: String, queueItemID: UUID) async throws -> (Paper, Bool) {
        let paperID = UUID()
        let paperDir = paperDirectory(for: paperID)
        let imgDir = paperDir.appendingPathComponent("img", isDirectory: true)
        let destinationPDF = paperDir.appendingPathComponent("original.pdf")

        updateQueueItem(queueItemID, status: .inProgress(.copyingPDF))
        activeImport = ActiveImportStatus(fileName: fileName, phase: .copyingPDF)

        do {
            try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destinationPDF.path) {
                try FileManager.default.removeItem(at: destinationPDF)
            }
            try FileManager.default.copyItem(at: stagedURL, to: destinationPDF)

            updateQueueItem(queueItemID, status: .inProgress(.tryingArxiv))
            activeImport?.phase = .tryingArxiv

            var importedPaper: Paper
            do {
                importedPaper = try await Self.importWithArxiv(pdfURL: destinationPDF, assetsDir: paperDir)
            } catch {
                updateQueueItem(queueItemID, status: .inProgress(.fallingBackToPDF))
                activeImport?.phase = .fallingBackToPDF
                importedPaper = try await Self.importWithPDF(pdfURL: destinationPDF, assetsDir: paperDir, originalFileName: fileName)
            }

            updateQueueItem(queueItemID, status: .inProgress(.saving))
            activeImport?.phase = .saving

            if let existing = paperToUpdate(matching: importedPaper) {
                let updated = try replaceContents(of: existing, with: importedPaper, from: paperDir)
                return (updated, true)
            }

            importedPaper.id = paperID
            try Self.writePaper(importedPaper, to: paperDir)

            tombstones.removeAll { $0.id == paperID }
            papers.insert(importedPaper, at: 0)
            saveMetadata()
            return (importedPaper, false)
        } catch {
            try? FileManager.default.removeItem(at: paperDir)
            throw error
        }
    }

    private func processStagedEPUB(stagedURL: URL, fileName: String, queueItemID: UUID) async throws -> Paper {
        let paperID = UUID()
        let paperDir = paperDirectory(for: paperID)
        let destinationEPUB = paperDir.appendingPathComponent("original.epub")

        updateQueueItem(queueItemID, status: .inProgress(.saving))
        activeImport = ActiveImportStatus(fileName: fileName, phase: .saving)

        do {
            try FileManager.default.createDirectory(at: paperDir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destinationEPUB.path) {
                try FileManager.default.removeItem(at: destinationEPUB)
            }
            try FileManager.default.copyItem(at: stagedURL, to: destinationEPUB)

            var importedPaper = try await Self.importWithEPUB(epubURL: destinationEPUB, assetsDir: paperDir)
            importedPaper.id = paperID
            try Self.writePaper(importedPaper, to: paperDir)

            tombstones.removeAll { $0.id == paperID }
            papers.insert(importedPaper, at: 0)
            saveMetadata()
            return importedPaper
        } catch {
            try? FileManager.default.removeItem(at: paperDir)
            throw error
        }
    }

    @discardableResult
    func importPDF(from sourceURL: URL) async -> Paper? {
        guard !isImporting else {
            lastError = "An import is already in progress."
            return nil
        }

        let fileName = sourceURL.lastPathComponent
        activeImport = ActiveImportStatus(fileName: fileName, phase: .copyingPDF)

        let paperID = UUID()
        let paperDir = paperDirectory(for: paperID)
        let imgDir = paperDir.appendingPathComponent("img", isDirectory: true)
        let destinationPDF = paperDir.appendingPathComponent("original.pdf")

        do {
            try Self.copySecurityScopedFile(from: sourceURL, to: destinationPDF, ensureParentDirectory: imgDir)

            activeImport?.phase = .tryingArxiv
            var importedPaper: Paper
            do {
                importedPaper = try await Self.importWithArxiv(pdfURL: destinationPDF, assetsDir: paperDir)
            } catch {
                activeImport?.phase = .fallingBackToPDF
                importedPaper = try await Self.importWithPDF(pdfURL: destinationPDF, assetsDir: paperDir, originalFileName: fileName)
            }

            activeImport?.phase = .saving
            importedPaper.id = paperID
            try Self.writePaper(importedPaper, to: paperDir)

            tombstones.removeAll { $0.id == paperID }
            papers.insert(importedPaper, at: 0)
            saveMetadata()
            activeImport = nil
            topicService.paperImported(importedPaper.id)
            equationService.paperImported(importedPaper.id)
            onLibraryMutated?()
            return importedPaper
        } catch {
            try? FileManager.default.removeItem(at: paperDir)
            activeImport = nil
            lastError = "Failed to import \(fileName): \(error.localizedDescription)"
            return nil
        }
    }

    private func importPaperVoicePackage(fromStagedURL zipURL: URL) async throws -> Paper {
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("papervoice-unpack-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        try await Task.detached(priority: .userInitiated) {
            try ZipArchive.extractZip(at: zipURL, to: stagingDir)
        }.value

        let packageRoot = try Self.locatePaperRoot(inside: stagingDir)
        let paperJSONURL = packageRoot.appendingPathComponent("paper.json")
        let data = try Data(contentsOf: paperJSONURL)
        let paper = try Self.makeDecoder().decode(Paper.self, from: data)

        let destDir = paperDirectory(for: paper.id)
        try Self.copyDirectoryContents(from: packageRoot, to: destDir)

        tombstones.removeAll { $0.id == paper.id }

        if let existingIdx = papers.firstIndex(where: { $0.id == paper.id }) {
            papers[existingIdx] = paper
        } else {
            papers.insert(paper, at: 0)
        }

        let progressURL = destDir.appendingPathComponent("progress.json")
        if let pData = try? Data(contentsOf: progressURL),
           let progress = try? Self.makeDecoder().decode(PlaybackProgress.self, from: pData) {
            progressByPaperID[paper.id] = progress
        }

        saveMetadata()
        return paper
    }

    /// A PDF paper already in the library with the same title as `imported`. Short or generic titles
    /// never match, so two different papers called "Untitled" stay separate.
    private func paperToUpdate(matching imported: Paper) -> Paper? {
        let key = Self.titleMatchKey(imported.title)
        guard key.count >= 12 else { return nil }
        return papers.first { paper in
            paper.source != .epub
                && Self.titleMatchKey(paper.title) == key
                && FileManager.default.fileExists(atPath: originalPDFURL(for: paper.id).path)
        }
    }

    nonisolated static func titleMatchKey(_ title: String) -> String {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }

    /// Moves a fresh import from `stagingDir` into `existing`'s folder, keeping its id, import date,
    /// shelf and topics. Highlights and notes stay; their anchors re-attach by text. Playback restarts.
    private func replaceContents(of existing: Paper, with imported: Paper, from stagingDir: URL) throws -> Paper {
        let fm = FileManager.default
        let paperDir = paperDirectory(for: existing.id)
        var updated = imported
        updated.id = existing.id
        updated.importedAt = existing.importedAt
        updated.shelfOverride = existing.shelfOverride
        updated.topics = existing.topics

        try Self.replaceAssetsAndWritePaper(updated, from: stagingDir, to: paperDir)
        let newPDF = stagingDir.appendingPathComponent("original.pdf")
        let oldPDF = originalPDFURL(for: existing.id)
        _ = try fm.replaceItemAt(oldPDF, withItemAt: newPDF)
        try? fm.removeItem(at: stagingDir)

        if let idx = papers.firstIndex(where: { $0.id == existing.id }) {
            papers[idx] = updated
        }
        progressByPaperID.removeValue(forKey: existing.id)
        utteranceCountByPaperID.removeValue(forKey: existing.id)
        saveMetadata()
        // New content: any recovery in flight for the old equations is stale, and the new ones start unattempted.
        equationService.contentReplaced(for: existing.id)
        return updated
    }

    func reimport(paper: Paper, using source: ImportSource) async {
        guard !isImporting else {
            lastError = "An import is already in progress."
            return
        }

        let paperDir = paperDirectory(for: paper.id)
        let pdfURL = originalPDFURL(for: paper.id)
        guard FileManager.default.fileExists(atPath: pdfURL.path) else {
            lastError = "Original PDF is missing for \(paper.title)."
            return
        }

        let phase: ImportPhase = (source == .arxivHTML) ? .tryingArxiv : .fallingBackToPDF
        activeImport = ActiveImportStatus(fileName: paper.title, phase: phase)

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("papervoice-reimport-\(UUID().uuidString)", isDirectory: true)
        let stagingImgDir = stagingDir.appendingPathComponent("img", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: stagingImgDir, withIntermediateDirectories: true)

            var updatedPaper: Paper
            switch source {
            case .arxivHTML:
                updatedPaper = try await Self.importWithArxiv(pdfURL: pdfURL, assetsDir: stagingDir)
            case .pdfOnDevice:
                updatedPaper = try await Self.importWithPDF(pdfURL: pdfURL, assetsDir: stagingDir, originalFileName: nil)
            case .epub:
                throw ImportError.parse("EPUB books cannot be re-imported from a PDF.")
            }

            activeImport?.phase = .saving
            updatedPaper.id = paper.id
            updatedPaper.importedAt = paper.importedAt
            updatedPaper.shelfOverride = paper.shelfOverride
            updatedPaper.topics = paper.topics

            try Self.replaceAssetsAndWritePaper(updatedPaper, from: stagingDir, to: paperDir)
            try? FileManager.default.removeItem(at: stagingDir)

            if let idx = papers.firstIndex(where: { $0.id == paper.id }) {
                papers[idx] = updatedPaper
            }
            progressByPaperID.removeValue(forKey: paper.id)
            utteranceCountByPaperID.removeValue(forKey: paper.id)
            listeningSecondsByPaperID.removeValue(forKey: paper.id)
            saveMetadata()
            activeImport = nil
            onLibraryMutated?()
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            activeImport = nil
            lastError = "Re-import failed: \(error.localizedDescription)"
        }
    }

    /// Moves a paper, with its highlights and notes, to Recently Deleted.
    func delete(paper: Paper) {
        let deleted = DeletedPaper(
            id: paper.id,
            title: paper.title,
            authors: paper.authors,
            collectionIDs: collections(for: paper.id).map(\.id),
            lastOpened: lastOpenedByPaperID[paper.id],
            utteranceCount: utteranceCountByPaperID[paper.id]
        )
        do {
            try deletedPapers.add(deleted, from: paperDirectory(for: paper.id))
        } catch {
            lastError = "\(paper.title) couldn't be deleted: \(error.localizedDescription)"
            return
        }
        recentlyDeleted = deletedPapers.papers()

        papers.removeAll { $0.id == paper.id }
        progressByPaperID.removeValue(forKey: paper.id)
        lastOpenedByPaperID.removeValue(forKey: paper.id)
        utteranceCountByPaperID.removeValue(forKey: paper.id)
        listeningSecondsByPaperID.removeValue(forKey: paper.id)

        for idx in collections.indices {
            collections[idx].paperIDs.removeAll { $0 == paper.id }
        }
        tombstones.removeAll { $0.id == paper.id }
        tombstones.append(PaperTombstone(id: paper.id, at: deleted.deletedAt))

        saveMetadata()
        onLibraryMutated?()
    }

    // MARK: - Recently Deleted

    func restore(_ deleted: DeletedPaper) {
        do {
            try deletedPapers.restore(deleted.id, to: paperDirectory(for: deleted.id))
        } catch {
            lastError = "\(deleted.title) couldn't be restored: \(error.localizedDescription)"
            return
        }
        tombstones.removeAll { $0.id == deleted.id }
        for idx in collections.indices where deleted.collectionIDs.contains(collections[idx].id) {
            if !collections[idx].paperIDs.contains(deleted.id) {
                collections[idx].paperIDs.append(deleted.id)
            }
        }
        lastOpenedByPaperID[deleted.id] = deleted.lastOpened
        utteranceCountByPaperID[deleted.id] = deleted.utteranceCount
        recentlyDeleted = deletedPapers.papers()

        saveMetadata()
        loadLibrary()
        onLibraryMutated?()
    }

    func deletePermanently(_ deleted: [DeletedPaper]) {
        for paper in deleted {
            do {
                try deletedPapers.remove(paper.id)
            } catch {
                lastError = "\(paper.title) couldn't be deleted: \(error.localizedDescription)"
            }
        }
        recentlyDeleted = deletedPapers.papers()
    }

    // MARK: - Progress & Metadata

    func progress(for paperID: UUID) -> PlaybackProgress? {
        progressByPaperID[paperID]
    }

    func progressFraction(for paper: Paper) -> Double {
        guard let progress = progressByPaperID[paper.id] else { return 0 }
        let total: Int
        if let known = utteranceCountByPaperID[paper.id], known > 0 {
            total = known
        } else {
            // Reasonable fallback estimate before script has been built on this device.
            total = max(1, paper.blocks.count * 2)
        }
        guard total > 1 else { return progress.utteranceID > 0 ? 1 : 0 }
        return min(1.0, max(0.0, Double(progress.utteranceID) / Double(total - 1)))
    }

    func saveProgress(utteranceID: Int, for paperID: UUID) {
        let progress = PlaybackProgress(utteranceID: utteranceID, updatedAt: .now)
        progressByPaperID[paperID] = progress
        let progressURL = paperDirectory(for: paperID).appendingPathComponent("progress.json")
        do {
            let data = try Self.makeEncoder().encode(progress)
            try data.write(to: progressURL, options: .atomic)
        } catch {
            // Non-fatal: in-memory progress remains updated.
        }
    }

    /// Records the length of a paper's reading script, for progress and time left in the library.
    func saveScriptLength(utterances: Int, seconds: Double, for paperID: UUID) {
        guard utteranceCountByPaperID[paperID] != utterances
            || abs((listeningSecondsByPaperID[paperID] ?? 0) - seconds) > 1 else { return }
        utteranceCountByPaperID[paperID] = utterances
        listeningSecondsByPaperID[paperID] = seconds
        saveMetadata()
    }

    /// Whole listening time at normal speed, known once the paper has been opened.
    func listeningSeconds(for paper: Paper) -> Double? {
        listeningSecondsByPaperID[paper.id]
    }

    func markOpened(paperID: UUID) {
        lastOpenedByPaperID[paperID] = .now
        saveMetadata()
    }

    func lastOpenedDate(for paper: Paper) -> Date {
        lastOpenedByPaperID[paper.id] ?? progressByPaperID[paper.id]?.updatedAt ?? paper.importedAt
    }

    var continueListeningPaper: Paper? {
        // Prefer the most recently played paper with progress, else most recently opened paper.
        let withProgress = papers.compactMap { paper -> (Paper, Date)? in
            guard let p = progressByPaperID[paper.id] else { return nil }
            let opened = lastOpenedByPaperID[paper.id] ?? p.updatedAt
            return (paper, max(p.updatedAt, opened))
        }
        if let best = withProgress.max(by: { $0.1 < $1.1 }) {
            return best.0
        }
        return papers.max(by: { lastOpenedDate(for: $0) < lastOpenedDate(for: $1) })
    }

    // MARK: - Collections

    @discardableResult
    func createCollection(name: String) -> PaperCollection? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let collection = PaperCollection(name: trimmed)
        collections.append(collection)
        collections.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        saveMetadata()
        onLibraryMutated?()
        return collection
    }

    func renameCollection(_ collectionID: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = collections.firstIndex(where: { $0.id == collectionID }) else { return }
        collections[idx].name = trimmed
        collections.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        saveMetadata()
        onLibraryMutated?()
    }

    func deleteCollection(_ collectionID: UUID) {
        collections.removeAll { $0.id == collectionID }
        saveMetadata()
        onLibraryMutated?()
    }

    func togglePaper(_ paperID: UUID, inCollection collectionID: UUID) {
        guard let idx = collections.firstIndex(where: { $0.id == collectionID }) else { return }
        if let existing = collections[idx].paperIDs.firstIndex(of: paperID) {
            collections[idx].paperIDs.remove(at: existing)
        } else {
            collections[idx].paperIDs.append(paperID)
        }
        saveMetadata()
        onLibraryMutated?()
    }

    func collections(for paperID: UUID) -> [PaperCollection] {
        collections.filter { $0.paperIDs.contains(paperID) }
    }

    func applySyncedMetadata(_ metadata: LibraryMetadata) {
        collections = metadata.collections
        tombstones = metadata.deleted
        if let remoteOpened = metadata.lastOpened {
            let decoded = Self.decodeUUIDDateMap(remoteOpened)
            for (id, date) in decoded {
                if let existing = lastOpenedByPaperID[id] {
                    lastOpenedByPaperID[id] = max(existing, date)
                } else {
                    lastOpenedByPaperID[id] = date
                }
            }
        }
        saveMetadata()
        loadLibrary()
    }

    func currentMetadataSnapshot() -> LibraryMetadata {
        LibraryMetadata(
            collections: collections,
            deleted: tombstones,
            lastOpened: Self.encodeUUIDDateMap(lastOpenedByPaperID),
            utteranceCounts: Self.encodeUUIDIntMap(utteranceCountByPaperID),
            listeningSeconds: Dictionary(
                uniqueKeysWithValues: listeningSecondsByPaperID.map { ($0.key.uuidString, $0.value) }
            )
        )
    }

    /// Files a document on the Papers or Books shelf. Writes paper.json so the choice syncs with the paper.
    // MARK: - Document dates

    /// Papers imported before `documentDate` existed get one from their arXiv ID or the
    /// original PDF's metadata. EPUBs are skipped: their original file is not kept.
    private func backfillDocumentDates() {
        let jobs = papers
            .filter { $0.documentDate == nil && $0.source != .epub }
            .map { (id: $0.id, arxivID: $0.arxivID, pdfURL: originalPDFURL(for: $0.id)) }
        guard !jobs.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            var found: [UUID: PaperDate] = [:]
            for job in jobs {
                var creation: Date?
                var modification: Date?
                if job.arxivID == nil, let document = PDFDocument(url: job.pdfURL) {
                    creation = document.documentAttributes?[PDFDocumentAttribute.creationDateAttribute] as? Date
                    modification = document.documentAttributes?[PDFDocumentAttribute.modificationDateAttribute] as? Date
                }
                if let date = PaperDate.best(arxivID: job.arxivID, pdfCreation: creation, pdfModification: modification) {
                    found[job.id] = date
                }
            }
            guard !found.isEmpty else { return }
            await self?.applyDocumentDates(found)
        }
    }

    private func applyDocumentDates(_ dates: [UUID: PaperDate]) {
        for (id, date) in dates {
            guard let idx = papers.firstIndex(where: { $0.id == id }), papers[idx].documentDate == nil else { continue }
            papers[idx].documentDate = date
            try? Self.writePaper(papers[idx], to: paperDirectory(for: id))
        }
    }

    func setShelf(_ shelf: Shelf, for paper: Paper) {
        guard let idx = papers.firstIndex(where: { $0.id == paper.id }) else { return }
        var updated = papers[idx]
        // Matching the automatic result clears the override instead of pinning it.
        updated.shelfOverride = nil
        updated.shelfOverride = (updated.shelf == shelf) ? nil : shelf
        papers[idx] = updated
        do {
            try Self.writePaper(updated, to: paperDirectory(for: paper.id))
        } catch {
            // Non-fatal: the choice still applies for this session.
        }
        saveMetadata()
    }

    // MARK: - Topics

    /// The topic tree (field, subtopic, ...), biggest branches first, with rolled-up counts.
    var topicTree: [TopicNode] { TopicIndex.tree(for: papers) }

    /// Items at or below a topic node.
    func papers(inTopic node: [String]) -> [Paper] {
        papers.filter { $0.topics?.belongs(to: node) ?? false }
    }

    /// Stores an automatic result. Never replaces a user edit. Returns false when it was skipped.
    @discardableResult
    func applyAutoTopics(_ assignment: TopicAssignment, for paperID: UUID) -> Bool {
        guard let idx = papers.firstIndex(where: { $0.id == paperID }),
              papers[idx].topics?.source != .user, assignment.source != .user else { return false }
        papers[idx].topics = assignment
        persistTopics(of: [papers[idx]])
        return true
    }

    /// Stores the user's choice. An empty list clears the topics, so the next automatic run may fill them.
    func setUserTopics(_ paths: [[String]], for paperID: UUID) {
        guard let idx = papers.firstIndex(where: { $0.id == paperID }) else { return }
        papers[idx].topics = TopicAssignment.make(
            paths: paths, source: .user, reusing: TopicIndex.existingPaths(in: papers, limit: 200)
        )
        persistTopics(of: [papers[idx]])
        onLibraryMutated?()
    }

    /// Renames, merges or moves a topic node everywhere: every path at or under `old` is re-rooted at `new`.
    /// Renaming onto an existing node merges the two. Touched items become user-owned.
    func replaceTopicNode(_ old: [String], with new: [String]) {
        guard let target = TopicNormalizer.normalizePath(new) else { return }
        let reused = TopicNormalizer.reusePath(target, existing: TopicIndex.existingPaths(in: papers, limit: 200))
        var changed: [Paper] = []
        for idx in papers.indices {
            guard let topics = papers[idx].topics, topics.belongs(to: old) else { continue }
            papers[idx].topics = topics.replacingNode(old, with: reused)
            changed.append(papers[idx])
        }
        persistTopics(of: changed)
        if !changed.isEmpty { onLibraryMutated?() }
    }

    /// Applies recovery outcomes to a paper's equation blocks. A block is touched only when it still holds the same
    /// crop (`imagePath`) and no LaTeX, so results for replaced content are dropped. Returns how many blocks changed.
    @discardableResult
    func applyEquationRecovery(
        _ results: [(blockID: String, imagePath: String, outcome: EquationRecoveryOutcome)],
        recognizerID: String,
        to paperID: UUID
    ) -> Int {
        guard let idx = papers.firstIndex(where: { $0.id == paperID }) else { return 0 }
        var byID: [String: Int] = [:]
        for (i, block) in papers[idx].blocks.enumerated() { byID[block.id] = i }
        var changed = 0
        for result in results {
            guard let i = byID[result.blockID],
                  case .equation(let eq) = papers[idx].blocks[i].kind,
                  eq.imagePath == result.imagePath,
                  let updated = eq.applying(result.outcome, recognizerID: recognizerID) else { continue }
            papers[idx].blocks[i].kind = .equation(updated)
            changed += 1
        }
        return changed
    }

    /// Writes a paper's paper.json off the main thread and returns when it is on disk, so callers can write in order.
    func persistPaper(_ paperID: UUID) async {
        guard let paper = papers.first(where: { $0.id == paperID }) else { return }
        let dir = paperDirectory(for: paperID)
        await Task.detached(priority: .utility) { try? Self.writePaper(paper, to: dir) }.value
        onLibraryMutated?()
    }

    /// Writes paper.json off the main thread. The write bumps the file date, so the change syncs like a shelf override.
    private func persistTopics(of changed: [Paper]) {
        guard !changed.isEmpty else { return }
        let jobs = changed.map { ($0, paperDirectory(for: $0.id)) }
        Task.detached(priority: .utility) {
            for (paper, dir) in jobs {
                try? Self.writePaper(paper, to: dir)
            }
        }
    }

    func saveMetadata() {
        let metadata = currentMetadataSnapshot()
        do {
            let data = try Self.makeEncoder().encode(metadata)
            try data.write(to: libraryMetadataURL, options: .atomic)
        } catch {
            // Non-fatal
        }
    }

    // MARK: - Search & Sort Helpers

    func filteredPapers(
        query: String,
        collectionID: UUID?,
        sortOrder: LibrarySortOrder
    ) -> [Paper] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let collectionPaperIDs: Set<UUID>? = collectionID.flatMap { cid in
            collections.first(where: { $0.id == cid }).map { Set($0.paperIDs) }
        }

        let matching = papers.filter { paper in
            if let collectionPaperIDs, !collectionPaperIDs.contains(paper.id) {
                return false
            }
            if trimmedQuery.isEmpty {
                return true
            }
            return Self.paper(paper, matches: trimmedQuery)
        }

        return matching.sorted { lhs, rhs in
            switch sortOrder {
            case .recentlyOpened:
                let ld = lastOpenedDate(for: lhs)
                let rd = lastOpenedDate(for: rhs)
                if ld != rd { return ld > rd }
                return lhs.importedAt > rhs.importedAt
            case .recentlyAdded:
                if lhs.importedAt != rhs.importedAt { return lhs.importedAt > rhs.importedAt }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            case .title:
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        }
    }

    static func paper(_ paper: Paper, matches query: String) -> Bool {
        if paper.title.localizedCaseInsensitiveContains(query) { return true }
        if paper.authors.contains(where: { $0.localizedCaseInsensitiveContains(query) }) { return true }
        if let arxivID = paper.arxivID, arxivID.localizedCaseInsensitiveContains(query) { return true }

        for block in paper.blocks {
            switch block.kind {
            case .heading(_, _, let text):
                if text.localizedCaseInsensitiveContains(query) { return true }
            case .paragraph(let inlines):
                if inlines.displayText.localizedCaseInsensitiveContains(query) { return true }
            case .list(_, let items):
                if items.contains(where: { $0.displayText.localizedCaseInsensitiveContains(query) }) { return true }
            case .table(let table):
                if table.caption.displayText.localizedCaseInsensitiveContains(query) { return true }
            case .figure(let figure):
                if figure.caption.displayText.localizedCaseInsensitiveContains(query) { return true }
            case .code(let caption, let text):
                if caption?.displayText.localizedCaseInsensitiveContains(query) == true { return true }
                if text.localizedCaseInsensitiveContains(query) { return true }
            case .equation(let eq):
                if eq.rawText?.localizedCaseInsensitiveContains(query) == true { return true }
            case .reference(_, let content):
                if content.displayText.localizedCaseInsensitiveContains(query) { return true }
            }
        }
        return false
    }

    nonisolated static func sanitizedFileName(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>\n\r\t")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let clipped = String(cleaned.prefix(60)).trimmingCharacters(in: .whitespacesAndNewlines)
        return clipped.isEmpty ? "Paper" : clipped
    }

    // MARK: - Nonisolated File & Import Helpers

    private nonisolated static func stageSecurityScopedFile(from sourceURL: URL, to destinationURL: URL) throws {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.copyItem(at: sourceURL, to: destinationURL)
    }

    private nonisolated static func copySecurityScopedFile(
        from sourceURL: URL,
        to destinationURL: URL,
        ensureParentDirectory: URL
    ) throws {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let fm = FileManager.default
        try fm.createDirectory(at: ensureParentDirectory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.copyItem(at: sourceURL, to: destinationPDFURL(destinationURL))
    }

    private nonisolated static func destinationPDFURL(_ url: URL) -> URL { url }

    private nonisolated static func locatePaperRoot(inside directory: URL) throws -> URL {
        let fm = FileManager.default
        let directPaper = directory.appendingPathComponent("paper.json")
        if fm.fileExists(atPath: directPaper.path) {
            return directory
        }
        let entries = try fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        for entry in entries {
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir, fm.fileExists(atPath: entry.appendingPathComponent("paper.json").path) {
                return entry
            }
        }
        throw ZipArchiveError.invalidArchive
    }

    private nonisolated static func copyDirectoryContents(from sourceDir: URL, to destDir: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destDir.path) {
            try fm.removeItem(at: destDir)
        }
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let items = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for item in items {
            let dest = destDir.appendingPathComponent(item.lastPathComponent)
            try fm.copyItem(at: item, to: dest)
        }
    }

    private nonisolated static func importWithArxiv(pdfURL: URL, assetsDir: URL) async throws -> Paper {
        let importer = ArxivImporter()
        return try await importer.importPaper(pdfURL: pdfURL, assetsDir: assetsDir)
    }

    private nonisolated static func importWithPDF(pdfURL: URL, assetsDir: URL, originalFileName: String?) async throws -> Paper {
        let importer = PDFImporter()
        return try await importer.importPaper(pdfURL: pdfURL, assetsDir: assetsDir, originalFileName: originalFileName)
    }

    private nonisolated static func importWithEPUB(epubURL: URL, assetsDir: URL) async throws -> Paper {
        let importer = EPUBImporter()
        return try await importer.importBook(epubURL: epubURL, assetsDir: assetsDir)
    }

    private nonisolated static func importErrorMessage(_ error: Error) -> String {
        if let importError = error as? ImportError {
            switch importError {
            case .parse(let message): return message
            case .htmlUnavailable(let message): return message
            case .network(let message): return message
            case .notArxiv: return "Not an arXiv paper."
            case .unreadablePDF: return "Could not read PDF."
            }
        }
        return error.localizedDescription
    }

    private nonisolated static func writePaper(_ paper: Paper, to paperDir: URL) throws {
        let data = try makeEncoder().encode(paper)
        let paperURL = paperDir.appendingPathComponent("paper.json")
        try data.write(to: paperURL, options: .atomic)
    }

    private nonisolated static func replaceAssetsAndWritePaper(_ paper: Paper, from stagingDir: URL, to paperDir: URL) throws {
        let fm = FileManager.default
        let destImg = paperDir.appendingPathComponent("img", isDirectory: true)
        let srcImg = stagingDir.appendingPathComponent("img", isDirectory: true)

        if fm.fileExists(atPath: destImg.path) {
            try fm.removeItem(at: destImg)
        }
        if fm.fileExists(atPath: srcImg.path) {
            try fm.moveItem(at: srcImg, to: destImg)
        } else {
            try fm.createDirectory(at: destImg, withIntermediateDirectories: true)
        }

        try? fm.removeItem(at: paperDir.appendingPathComponent("progress.json"))
        try? fm.removeItem(at: paperDir.appendingPathComponent("math_cache.json"))
        try writePaper(paper, to: paperDir)
    }

    private static func decodeUUIDDateMap(_ raw: [String: Date]?) -> [UUID: Date] {
        guard let raw else { return [:] }
        var result: [UUID: Date] = [:]
        for (key, value) in raw {
            if let uuid = UUID(uuidString: key) {
                result[uuid] = value
            }
        }
        return result
    }

    private static func encodeUUIDDateMap(_ map: [UUID: Date]) -> [String: Date] {
        var result: [String: Date] = [:]
        for (id, date) in map {
            result[id.uuidString] = date
        }
        return result
    }

    private static func decodeUUIDIntMap(_ raw: [String: Int]?) -> [UUID: Int] {
        guard let raw else { return [:] }
        var result: [UUID: Int] = [:]
        for (key, value) in raw {
            if let uuid = UUID(uuidString: key) {
                result[uuid] = value
            }
        }
        return result
    }

    private static func encodeUUIDIntMap(_ map: [UUID: Int]) -> [String: Int] {
        var result: [String: Int] = [:]
        for (id, value) in map {
            result[id.uuidString] = value
        }
        return result
    }

    nonisolated static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    nonisolated static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

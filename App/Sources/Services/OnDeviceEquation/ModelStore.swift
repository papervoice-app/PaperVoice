import CryptoKit
import EquationRecovery
import Foundation
import Observation
import OSLog

private let modelLog = Logger(subsystem: "local.papervoice.app", category: "equation-model")

/// Where the on-device equation model (MinerU2.5-Pro, 4-bit MLX, about 640 MB) lives, and how it gets there:
///
/// - a folder named `MinerU2.5-Pro-4bit` dropped into `Documents/Import` is moved into place,
/// - or a zip downloaded from `downloadURL` (hidden in the UI while that is nil).
///
/// The model sits in Application Support/Models, excluded from backup and iCloud.
@Observable
@MainActor
final class ModelStore: NSObject {
    static let shared = ModelStore()

    /// Zip of the model. The archive holds the model files at its top level, or inside one folder.
    /// TODO: host the zip and set this and `downloadSHA256`. The Download button stays hidden while either is nil.
    nonisolated static let downloadURL: URL? = nil
    /// Lowercase hex SHA-256 of that zip. A download without a checksum is refused.
    nonisolated static let downloadSHA256: String? = nil
    nonisolated static let sessionIdentifier = "local.papervoice.app.equation-model"

    enum Activity: Equatable {
        case idle
        case downloading(Double)
        case installing
    }

    private(set) var isInstalled = false
    private(set) var installedBytes: Int64 = 0
    private(set) var activity: Activity = .idle
    /// Last problem, in plain words. Cleared when a new attempt starts.
    private(set) var errorMessage: String?

    var canDownload: Bool { Self.downloadURL != nil && Self.downloadSHA256 != nil }

    /// Application Support/Models/MinerU2.5-Pro-4bit
    nonisolated static var modelDirectory: URL {
        modelsRoot.appendingPathComponent(MinerUModelLayout.folderName, isDirectory: true)
    }

    nonisolated private static var modelsRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Models", isDirectory: true)
    }

    @ObservationIgnored private var session: URLSession?
    @ObservationIgnored private var downloadTask: URLSessionDownloadTask?

    private override init() {
        super.init()
        refresh()
    }

    // MARK: - Status

    /// Re-reads the disk. Cheap.
    func refresh() {
        let dir = Self.modelDirectory
        isInstalled = MinerUModelLayout.isValid(dir)
        installedBytes = isInstalled ? Self.folderSize(dir) : 0
    }

    nonisolated private static func folderSize(_ dir: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: Set(keys))
            total += Int64(values?.fileSize ?? 0)
        }
        return total
    }

    nonisolated private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    // MARK: - Import folder

    /// Moves `Import/MinerU2.5-Pro-4bit` into place when it is a complete model. Called at launch and when the app
    /// becomes active, like the `gemini.key` import. A folder that is not a complete model stays where it is.
    func importFromDropFolderIfPresent() {
        let source = LibraryStore.importFolderURL.appendingPathComponent(MinerUModelLayout.folderName, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path), activity == .idle else { return }
        guard MinerUModelLayout.isValid(source) else {
            errorMessage = "The folder \(MinerUModelLayout.folderName) in the Import folder is incomplete. It needs config.json, tokenizer.json and a .safetensors file."
            return
        }
        do {
            try install(folder: source, move: true)
            errorMessage = nil
            modelLog.info("equation model imported from the Import folder")
        } catch {
            errorMessage = "Could not move the model into place: \(error.localizedDescription)"
        }
    }

    /// Puts a validated model folder at `destination`, replacing what is there.
    nonisolated private static func place(folder: URL, move: Bool, at destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        excludeFromBackup(destination.deletingLastPathComponent())
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        if move { try fm.moveItem(at: folder, to: destination) } else { try fm.copyItem(at: folder, to: destination) }
        excludeFromBackup(destination)
    }

    private func install(folder: URL, move: Bool) throws {
        // Unload first so a running model does not keep the old files open.
        Task { await MinerUEquationRecognizer.shared.unload() }
        try Self.place(folder: folder, move: move, at: Self.modelDirectory)
        refresh()
    }

    // MARK: - Delete

    func delete() {
        Task { await MinerUEquationRecognizer.shared.unload() }
        try? FileManager.default.removeItem(at: Self.modelDirectory)
        errorMessage = nil
        refresh()
    }

    // MARK: - Download

    func startDownload() {
        guard canDownload, let url = Self.downloadURL, activity == .idle else { return }
        errorMessage = nil
        activity = .downloading(0)
        let task = backgroundSession().downloadTask(with: url)
        downloadTask = task
        task.resume()
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        if case .downloading = activity { activity = .idle }
    }

    /// Reconnects to a download that kept running while the app was not. Called from the background-session event.
    func reconnectBackgroundSession() {
        _ = backgroundSession()
    }

    private func backgroundSession() -> URLSession {
        if let session { return session }
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.allowsExpensiveNetworkAccess = true
        let created = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        session = created
        return created
    }

    nonisolated private static var downloadedArchive: URL {
        modelsRoot.appendingPathComponent(".download", isDirectory: true).appendingPathComponent("model.zip")
    }

    // MARK: - Install a downloaded archive

    /// Checks the archive's SHA-256, unpacks it and puts the model in place. Deletes the archive when done.
    func installArchive(at archive: URL, expectedSHA256: String?, destination: URL? = nil) async {
        activity = .installing
        errorMessage = nil
        let target = destination ?? Self.modelDirectory
        let result: Result<Void, Error> = await Task.detached(priority: .utility) {
            Result { try Self.verifyUnpackAndPlace(archive: archive, expectedSHA256: expectedSHA256, destination: target) }
        }.value
        try? FileManager.default.removeItem(at: archive)
        activity = .idle
        switch result {
        case .success:
            if destination == nil {
                await MinerUEquationRecognizer.shared.unload()
                refresh()
            }
            modelLog.info("equation model installed")
        case .failure(let error):
            errorMessage = (error as? ModelInstallError)?.errorDescription ?? "Could not install the model: \(error.localizedDescription)"
            modelLog.error("equation model install failed: \(String(describing: error), privacy: .public)")
        }
    }

    nonisolated private static func verifyUnpackAndPlace(archive: URL, expectedSHA256: String?, destination: URL) throws {
        guard let expectedSHA256, !expectedSHA256.isEmpty else { throw ModelInstallError.missingChecksum }
        guard try sha256Hex(of: archive) == expectedSHA256.lowercased() else { throw ModelInstallError.checksumMismatch }

        let fm = FileManager.default
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try StreamingUnzip.extract(archive: archive, to: staging)

        // Model files at the top, or inside a single folder.
        var root = staging
        if !MinerUModelLayout.isValid(root) {
            let children = (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            let folders = children.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            guard folders.count == 1, MinerUModelLayout.isValid(folders[0]) else { throw ModelInstallError.incompleteModel }
            root = folders[0]
        }
        try place(folder: root, move: true, at: destination)
    }

    nonisolated static func sha256Hex(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let piece = try handle.read(upToCount: 4 << 20), !piece.isEmpty { hasher.update(data: piece) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum ModelInstallError: LocalizedError {
    case missingChecksum
    case checksumMismatch
    case incompleteModel

    var errorDescription: String? {
        switch self {
        case .missingChecksum: "The download has no checksum to verify, so it was not installed."
        case .checksumMismatch: "The downloaded file did not match its checksum. It was not installed. Try again."
        case .incompleteModel: "The downloaded archive is not a complete model."
        }
    }
}

// MARK: - URLSession delegate

extension ModelStore: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor in self.activity = .downloading(min(1, fraction)) }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // `location` is deleted when this returns, so move it first.
        let kept = Self.downloadedArchive
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
            Self.excludeFromBackup(kept.deletingLastPathComponent())
            try? fm.removeItem(at: kept)
            try fm.moveItem(at: location, to: kept)
        } catch {
            Task { @MainActor in
                self.activity = .idle
                self.errorMessage = "Could not save the download: \(error.localizedDescription)"
            }
            return
        }
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? fm.removeItem(at: kept)
            Task { @MainActor in
                self.activity = .idle
                self.errorMessage = "The server answered with status \(http.statusCode)."
            }
            return
        }
        Task { @MainActor in
            await self.installArchive(at: kept, expectedSHA256: Self.downloadSHA256)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, (error as? URLError)?.code != .cancelled else { return }
        Task { @MainActor in
            self.activity = .idle
            self.errorMessage = "The download failed: \(error.localizedDescription)"
        }
    }
}

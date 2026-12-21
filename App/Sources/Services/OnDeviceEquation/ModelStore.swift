import CryptoKit
import EquationRecovery
import Foundation
import Observation
import OSLog

private let modelLog = Logger(subsystem: "local.papervoice.app", category: "equation-model")

/// Where on-device equation models live, and how they get there:
///
/// - drop any supported model folder (`GLM-OCR-4bit`, `GLM-OCR-8bit`, `Uzhi-OCR-Luma-3.1`, or `MinerU2.5-Pro-4bit` —
///   or any folder whose `config.json` declares a supported `model_type`) into `Documents/Import`,
/// - or download a verified zip from `downloadURL` (hidden in the UI while that is nil).
///
/// Models sit in `Application Support/Models`, excluded from backup and iCloud.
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
    private static let selectedFolderKey = "pdf.onDeviceEquationModelFolder"

    struct InstalledModel: Identifiable, Equatable, Sendable {
        let model: OnDeviceEquationModel
        let folderName: String
        let directory: URL
        let bytes: Int64
        var id: String { folderName }
    }

    enum Activity: Equatable {
        case idle
        case downloading(Double)
        case installing
    }

    private(set) var installedModels: [InstalledModel] = []
    private(set) var selectedFolderName: String?
    private(set) var isInstalled = false
    private(set) var installedBytes: Int64 = 0
    private(set) var activity: Activity = .idle
    private(set) var downloadingModel: OnDeviceEquationModel?
    /// Last problem, in plain words. Cleared when a new attempt starts.
    private(set) var errorMessage: String?

    var canDownload: Bool { Self.downloadURL != nil && Self.downloadSHA256 != nil }
    @ObservationIgnored private var hfDownloadTask: Task<Void, Never>?

    /// The active installed model entry, or nil when none are installed.
    var activeEntry: InstalledModel? {
        if let selectedFolderName,
           let match = installedModels.first(where: { $0.folderName == selectedFolderName }) {
            return match
        }
        return installedModels.first
    }

    /// The active model family (`GLM-OCR`, `Uzhi-OCR Luma 3.1`, or `MinerU2.5-Pro`), or nil when none is installed.
    var installedModel: OnDeviceEquationModel? { activeEntry?.model }

    /// Directory of the active installed model, falling back to the legacy MinerU path when none is installed.
    var installedModelDirectory: URL { activeEntry?.directory ?? Self.modelDirectory }

    /// Legacy default path: `Application Support/Models/MinerU2.5-Pro-4bit`.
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
        selectedFolderName = UserDefaults.standard.string(forKey: Self.selectedFolderKey)
        refresh()
    }

    // MARK: - Status

    /// Scans `Application Support/Models` for all valid supported models. Cheap.
    func refresh() {
        let fm = FileManager.default
        let root = Self.modelsRoot
        let entries = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { url in
                let name = url.lastPathComponent
                guard !name.hasPrefix(".") else { return false }
                return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .compactMap { url -> InstalledModel? in
                guard OnDeviceEquationModel.isValidModelDirectory(url, fileManager: fm),
                      let model = OnDeviceEquationModel.detect(in: url, fileManager: fm) else { return nil }
                return InstalledModel(model: model, folderName: url.lastPathComponent, directory: url, bytes: Self.folderSize(url))
            }
            .sorted { lhs, rhs in
                let li = OnDeviceEquationModel.preferenceOrder.firstIndex(of: lhs.model) ?? Int.max
                let ri = OnDeviceEquationModel.preferenceOrder.firstIndex(of: rhs.model) ?? Int.max
                if li != ri { return li < ri }
                return lhs.folderName.localizedStandardCompare(rhs.folderName) == .orderedAscending
            }

        installedModels = entries
        if let selected = selectedFolderName, !entries.contains(where: { $0.folderName == selected }) {
            selectedFolderName = entries.first?.folderName
            UserDefaults.standard.set(selectedFolderName, forKey: Self.selectedFolderKey)
        } else if selectedFolderName == nil, let first = entries.first {
            selectedFolderName = first.folderName
            UserDefaults.standard.set(selectedFolderName, forKey: Self.selectedFolderKey)
        }
        isInstalled = activeEntry != nil
        installedBytes = activeEntry?.bytes ?? 0
    }

    /// Selects an already-installed model folder and unloads any previously loaded weights.
    func selectModel(folderName: String) {
        guard installedModels.contains(where: { $0.folderName == folderName }),
              selectedFolderName != folderName else { return }
        selectedFolderName = folderName
        UserDefaults.standard.set(folderName, forKey: Self.selectedFolderKey)
        installedBytes = activeEntry?.bytes ?? 0
        Task { await MinerUEquationRecognizer.shared.unload() }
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

    /// Moves any supported model folder in `Documents/Import` into `Application Support/Models` and selects it.
    /// Called at launch and when the app becomes active, like the `gemini.key` import.
    func importFromDropFolderIfPresent() {
        let fm = FileManager.default
        let importRoot = LibraryStore.importFolderURL
        guard activity == .idle,
              let children = try? fm.contentsOfDirectory(at: importRoot, includingPropertiesForKeys: [.isDirectoryKey]) else { return }

        var lastImportedFolder: String?
        for source in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = source.lastPathComponent
            guard !name.hasPrefix("."),
                  (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let looksLikeModel = OnDeviceEquationModel.detect(in: source, fileManager: fm) != nil
                || name == MinerUModelLayout.folderName
                || name.localizedCaseInsensitiveContains("glm-ocr")
                || name.localizedCaseInsensitiveContains("uzhi-ocr")
            guard looksLikeModel else { continue }
            guard OnDeviceEquationModel.isValidModelDirectory(source, fileManager: fm) else {
                errorMessage = "The folder \(name) in the Import folder is incomplete or unsupported. It needs config.json (glm_ocr, qwen3_5 or qwen2_vl), tokenizer.json and a .safetensors file."
                continue
            }
            do {
                let destination = Self.modelsRoot.appendingPathComponent(name, isDirectory: true)
                try install(folder: source, move: true, at: destination)
                lastImportedFolder = name
                errorMessage = nil
                modelLog.info("equation model imported from the Import folder: \(name, privacy: .public)")
            } catch {
                errorMessage = "Could not move the model into place: \(error.localizedDescription)"
            }
        }
        if let lastImportedFolder {
            selectedFolderName = lastImportedFolder
            UserDefaults.standard.set(lastImportedFolder, forKey: Self.selectedFolderKey)
            refresh()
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

    private func install(folder: URL, move: Bool, at destination: URL) throws {
        // Unload first so a running model does not keep the old files open.
        Task { await MinerUEquationRecognizer.shared.unload() }
        try Self.place(folder: folder, move: move, at: destination)
        refresh()
    }

    // MARK: - Delete

    /// Deletes the active installed model (or the specified folder).
    func delete(folderName: String? = nil) {
        let targetName = folderName ?? activeEntry?.folderName
        guard let targetName else { return }
        let targetURL = Self.modelsRoot.appendingPathComponent(targetName, isDirectory: true)
        Task { await MinerUEquationRecognizer.shared.unload() }
        try? FileManager.default.removeItem(at: targetURL)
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
        hfDownloadTask?.cancel()
        hfDownloadTask = nil
        downloadTask?.cancel()
        downloadTask = nil
        downloadingModel = nil
        if case .downloading = activity { activity = .idle }
    }

    /// Downloads all required files for `model` directly from Hugging Face into `Application Support/Models/<folder>`.
    func downloadModel(_ model: OnDeviceEquationModel) {
        let files = model.downloadFiles
        guard !files.isEmpty, activity == .idle else { return }
        errorMessage = nil
        downloadingModel = model
        activity = .downloading(0)

        let totalExpected = max(1, model.totalDownloadBytes)
        let folderName = model.defaultFolderName
        let repoID = model.huggingFaceID
        let destination = Self.modelsRoot.appendingPathComponent(folderName, isDirectory: true)

        hfDownloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let staging = Self.modelsRoot.appendingPathComponent(".hf-staging-\(UUID().uuidString)", isDirectory: true)
            defer {
                try? FileManager.default.removeItem(at: staging)
                self.hfDownloadTask = nil
                self.downloadingModel = nil
            }
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: staging, withIntermediateDirectories: true)
                Self.excludeFromBackup(Self.modelsRoot)

                var completedBytes: Int64 = 0
                for file in files {
                    try Task.checkCancellation()
                    guard let url = URL(string: "https://huggingface.co/\(repoID)/resolve/main/\(file.filename)") else {
                        throw ModelInstallError.incompleteModel
                    }
                    let tempURL = try await self.downloadFile(url, expectedBytes: file.expectedBytes, baseBytes: completedBytes, totalBytes: totalExpected)
                    if let expectedSHA = file.sha256 {
                        let actualSHA = try await Task.detached(priority: .utility) {
                            try Self.sha256Hex(of: tempURL)
                        }.value
                        if actualSHA != expectedSHA.lowercased() {
                            try? fm.removeItem(at: tempURL)
                            throw ModelInstallError.checksumMismatch
                        }
                    }
                    let destFile = staging.appendingPathComponent(file.filename)
                    try? fm.removeItem(at: destFile)
                    try fm.moveItem(at: tempURL, to: destFile)
                    completedBytes += file.expectedBytes
                    self.activity = .downloading(min(1, Double(completedBytes) / Double(totalExpected)))
                }

                guard OnDeviceEquationModel.isValidModelDirectory(staging) else {
                    throw ModelInstallError.incompleteModel
                }
                self.activity = .installing
                await MinerUEquationRecognizer.shared.unload()
                try Self.place(folder: staging, move: true, at: destination)
                self.selectedFolderName = folderName
                UserDefaults.standard.set(folderName, forKey: Self.selectedFolderKey)
                self.activity = .idle
                self.refresh()
                modelLog.info("equation model downloaded from Hugging Face: \(model.displayName, privacy: .public)")
            } catch is CancellationError {
                self.activity = .idle
            } catch {
                self.activity = .idle
                self.errorMessage = (error as? ModelInstallError)?.errorDescription ?? "Could not download \(model.displayName): \(error.localizedDescription)"
                modelLog.error("equation model download failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func downloadFile(_ url: URL, expectedBytes: Int64, baseBytes: Int64, totalBytes: Int64) async throws -> URL {
        let holder = DownloadHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = FileProgressDelegate(
                    expectedBytes: expectedBytes,
                    baseBytes: baseBytes,
                    totalBytes: totalBytes,
                    continuation: continuation
                ) { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, case .downloading = self.activity else { return }
                        self.activity = .downloading(fraction)
                    }
                }
                let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
                let task = session.downloadTask(with: url)
                delegate.session = session
                holder.set(task: task, session: session)
                task.resume()
            }
        } onCancel: {
            holder.cancel()
        }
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
        if !OnDeviceEquationModel.isValidModelDirectory(root) {
            let children = (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            let folders = children.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            guard folders.count == 1, OnDeviceEquationModel.isValidModelDirectory(folders[0]) else { throw ModelInstallError.incompleteModel }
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

private final class DownloadHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var cancelled = false

    func set(task: URLSessionDownloadTask, session: URLSession) {
        lock.lock()
        self.task = task
        self.session = session
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel {
            task.cancel()
            session.invalidateAndCancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = task
        let s = session
        lock.unlock()
        t?.cancel()
        s?.invalidateAndCancel()
    }
}

private final class FileProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedBytes: Int64
    private let baseBytes: Int64
    private let totalBytes: Int64
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    weak var session: URLSession?

    init(
        expectedBytes: Int64,
        baseBytes: Int64,
        totalBytes: Int64,
        continuation: CheckedContinuation<URL, Error>,
        onProgress: @escaping @Sendable (Double) -> Void
    ) {
        self.expectedBytes = expectedBytes
        self.baseBytes = baseBytes
        self.totalBytes = totalBytes
        self.continuation = continuation
        self.onProgress = onProgress
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let sess = session
        session = nil
        lock.unlock()
        sess?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let cap = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        let clamped = min(totalBytesWritten, max(cap, 1))
        let fraction = min(1, Double(baseBytes + clamped) / Double(max(totalBytes, 1)))
        onProgress(fraction)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        let tempDir = FileManager.default.temporaryDirectory
        let kept = tempDir.appendingPathComponent("pv-hf-\(UUID().uuidString).part")
        do {
            try FileManager.default.moveItem(at: location, to: kept)
            finish(.success(kept))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        }
    }
}

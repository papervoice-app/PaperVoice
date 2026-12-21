import EquationRecovery
import Foundation
import GeminiClient
import Observation
import OSLog
import PaperModel
import SwiftMath

private let equationLog = Logger(subsystem: "local.papervoice.app", category: "equation-latex")

/// SwiftMath parse check usable off the main actor, for the glyph gate's fallback.
enum LatexParseCheck {
    static func canParse(_ latex: String) -> Bool {
        var error: NSError?
        let list = MTMathListBuilder.build(fromString: latex, error: &error)
        return list != nil && error == nil
    }
}

/// Recovers LaTeX for equations in PDF imports, in the background, so the reader can typeset them and
/// speech can read them. Each equation image goes to the chosen reader (MinerU on this device, or Gemini) once;
/// the answer is kept only when it passes `GlyphGate`. Every outcome that is not a transient failure is written
/// into paper.json with the reader's id, so later launches do not ask that reader again, while the other reader
/// may still try an equation the first one gave up on. Runs only with the "Recover equation LaTeX" setting on
/// and the chosen reader available.
@MainActor
final class EquationLaTeXService {
    /// Results are written to the store and disk in groups of this size, and once more when a paper finishes.
    private static let flushEvery = 8

    @ObservationIgnored private weak var store: LibraryStore?
    @ObservationIgnored private let settings: GeminiSettings
    @ObservationIgnored private var queue: [UUID] = []
    @ObservationIgnored private var queued: Set<UUID> = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    /// Bumped when a paper's contents are replaced, so results for the old equations are dropped.
    @ObservationIgnored private var epochs: [UUID: Int] = [:]
    @ObservationIgnored private var currentPaperID: UUID?
    @ObservationIgnored private var currentJob: Task<Void, Never>?
    /// Reader of the paper being processed now (includes the specific on-device model id).
    @ObservationIgnored private var runningRecognizerID: String?

    init(settings: GeminiSettings = .shared) {
        self.settings = settings
    }

    func attach(to store: LibraryStore) {
        self.store = store
        observeSettings()
    }

    // MARK: - Triggers

    /// After a PDF import finished (new paper or update in place).
    func paperImported(_ paperID: UUID) {
        enqueue([paperID])
    }

    /// A paper's blocks were replaced (re-import, or a newer PDF of the same paper): start over for it.
    func contentReplaced(for paperID: UUID) {
        epochs[paperID, default: 0] += 1
        if currentPaperID == paperID { currentJob?.cancel() }
        enqueue([paperID])
    }

    /// Papers already in the library that still have unattempted equations. Cheap when there are none.
    func backfill() {
        guard let store, let recognizerID = settings.activeEquationRecognizerID else { return }
        let ids = store.papers.filter { paper in
            paper.source == .pdfOnDevice
                && !EquationRecoveryPipeline.candidates(in: paper.blocks, recognizerID: recognizerID).isEmpty
        }.map(\.id)
        enqueue(ids)
    }

    func cancelAll() {
        queue.removeAll()
        queued.removeAll()
        worker?.cancel()
    }

    // MARK: - Settings

    /// Stops when the setting, key or selected on-device model changes; starts a backfill when one comes back.
    private func observeSettings() {
        withObservationTracking {
            _ = settings.activeEquationRecognizerID
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let recognizerID = self.settings.activeEquationRecognizerID
                // A run in progress belongs to the reader/model that was chosen when it started. Stop it, so a switch
                // does not keep using the old model or send images to Gemini; the next paper uses the new selection.
                if recognizerID != self.runningRecognizerID { self.currentJob?.cancel() }
                if recognizerID != nil { self.backfill() } else { self.cancelAll() }
                self.observeSettings()
            }
        }
    }

    // MARK: - Queue

    private func enqueue(_ ids: [UUID]) {
        guard settings.isEquationRecoveryActive else { return }
        for id in ids where queued.insert(id).inserted { queue.append(id) }
        guard worker == nil, !queue.isEmpty else { return }
        worker = Task(priority: .utility) { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while settings.isEquationRecoveryActive, let id = queue.first {
            queue.removeFirst()
            queued.remove(id)
            currentPaperID = id
            // The paper's run is its own task, so replacing one paper's contents cancels only that run.
            let job = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                await self.process(id)
            }
            currentJob = job
            await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            currentJob = nil
            currentPaperID = nil
        }
        worker = nil
    }

    /// Results of one paper's run that are not yet written.
    @MainActor private final class Batch {
        var pending: [(blockID: String, imagePath: String, outcome: EquationRecoveryOutcome)] = []
        var recovered = 0
    }

    private func process(_ paperID: UUID) async {
        guard let store,
              let paper = store.papers.first(where: { $0.id == paperID }),
              paper.source == .pdfOnDevice,
              let backend = settings.activeEquationBackend,
              let recognizerID = settings.activeEquationRecognizerID,
              let recognizer = makeRecognizer(for: backend) else { return }
        runningRecognizerID = recognizerID
        defer { runningRecognizerID = nil }
        let candidates = EquationRecoveryPipeline.candidates(in: paper.blocks, recognizerID: recognizerID)
        guard !candidates.isEmpty else { return }

        // One model, one GPU: a second on-device call at the same time only adds memory. Gemini is network-bound.
        let concurrency = backend == .onDevice ? 1 : 2
        let pipeline = EquationRecoveryPipeline(recognizer: recognizer, concurrency: concurrency, canRender: LatexParseCheck.canParse)
        let directory = store.paperDirectory(for: paperID)
        let epoch = epochs[paperID, default: 0]
        let batch = Batch()

        await pipeline.run(
            candidates,
            loadImage: { relativePath in
                try? Data(contentsOf: directory.appendingPathComponent(relativePath))
            },
            onResult: { [weak self] candidate, outcome in
                await self?.record(candidate, outcome, batch: batch, paperID: paperID, epoch: epoch, recognizerID: recognizerID)
            }
        )
        await flush(batch, paperID: paperID, epoch: epoch, recognizerID: recognizerID)
        equationLog.info("equation LaTeX: \(batch.recovered, privacy: .public) of \(candidates.count, privacy: .public) recovered")
    }

    private func makeRecognizer(for backend: EquationBackend) -> (any EquationRecognizer)? {
        switch backend {
        case .onDevice:
            return MinerUEquationRecognizer.shared
        case .gemini:
            guard let key = settings.apiKey, !key.isEmpty else { return nil }
            return GeminiEquationRecognizer(client: GeminiClient(apiKey: key), modelID: settings.resolvedModel.id)
        }
    }

    private func record(_ candidate: EquationCandidate, _ outcome: EquationRecoveryOutcome, batch: Batch,
                        paperID: UUID, epoch: Int, recognizerID: String) async {
        if case .recovered = outcome { batch.recovered += 1 }
        batch.pending.append((candidate.blockID, candidate.imagePath, outcome))
        if batch.pending.count >= Self.flushEvery {
            await flush(batch, paperID: paperID, epoch: epoch, recognizerID: recognizerID)
        }
    }

    /// Writes the batch into the store and paper.json. Dropped when the paper's contents were replaced meanwhile.
    private func flush(_ batch: Batch, paperID: UUID, epoch: Int, recognizerID: String) async {
        let results = batch.pending
        batch.pending.removeAll()
        guard !results.isEmpty, let store, epochs[paperID, default: 0] == epoch else { return }
        if store.applyEquationRecovery(results, recognizerID: recognizerID, to: paperID) > 0 {
            await store.persistPaper(paperID)
        }
    }
}

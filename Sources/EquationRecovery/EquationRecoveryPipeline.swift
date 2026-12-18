import Foundation
import PaperModel

/// One PDF equation waiting for LaTeX.
public struct EquationCandidate: Sendable, Equatable {
    public let blockID: String
    public let imagePath: String
    /// The PDF's own text for the equation (`Equation.rawText`).
    public let pdfText: String?
}

public enum EquationRecoveryOutcome: Sendable, Equatable {
    /// LaTeX passed the gate.
    case recovered(latex: String, basis: GlyphGate.Basis)
    /// The recognizer answered, but the gate did not trust the answer.
    case rejected(GlyphGate.Rejection)
    /// The recognizer saw no equation in the image.
    case notAnEquation
    /// The image file could not be read. Not retried: the crop is gone.
    case imageUnavailable
    /// Network, quota or backend error. Not recorded, so a later launch tries again.
    case failed(String)
}

extension Equation {
    /// This equation after `outcome`, or nil when nothing should change (a transient failure, or LaTeX already present).
    /// An accepted answer keeps `imagePath`, so the original crop stays available.
    public func applying(_ outcome: EquationRecoveryOutcome, recognizerID: String) -> Equation? {
        guard latex == nil else { return nil }
        var copy = self
        switch outcome {
        case .failed:
            return nil
        case .recovered(let latex, _):
            copy.latex = latex
            copy.latexSource = recognizerID
        case .rejected, .notAnEquation, .imageUnavailable:
            break
        }
        var attempts = copy.latexAttempts ?? []
        if !attempts.contains(recognizerID) { attempts.append(recognizerID) }
        copy.latexAttempts = attempts
        return copy
    }

    /// True when `recognizerID` should still try this equation: PDF crop present, no LaTeX, not tried by it yet.
    public func needsRecovery(by recognizerID: String) -> Bool {
        guard latex == nil, let imagePath, !imagePath.isEmpty else { return false }
        return !(latexAttempts ?? []).contains(recognizerID)
    }
}

/// Backend-agnostic recovery: recognizer, then sanitizer, then the glyph gate. Runs a bounded number of
/// recognizer calls at once, stops when cancelled, and gives up for the run after repeated failures.
public struct EquationRecoveryPipeline: Sendable {
    public let recognizer: any EquationRecognizer
    public let thresholds: GlyphGate.Thresholds
    public var concurrency: Int
    /// A run stops after this many failures in a row (offline, quota), instead of hammering the backend.
    public var maxConsecutiveFailures: Int
    private let canRender: @Sendable (String) -> Bool

    public init(
        recognizer: any EquationRecognizer,
        thresholds: GlyphGate.Thresholds = .init(),
        concurrency: Int = 2,
        maxConsecutiveFailures: Int = 3,
        canRender: @escaping @Sendable (String) -> Bool
    ) {
        self.recognizer = recognizer
        self.thresholds = thresholds
        self.concurrency = max(1, concurrency)
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.canRender = canRender
    }

    /// Equations in `blocks` that `recognizerID` has not handled yet, in reading order.
    public static func candidates(in blocks: [Block], recognizerID: String) -> [EquationCandidate] {
        blocks.compactMap { block in
            guard case .equation(let eq) = block.kind, eq.needsRecovery(by: recognizerID), let path = eq.imagePath else { return nil }
            return EquationCandidate(blockID: block.id, imagePath: path, pdfText: eq.rawText)
        }
    }

    /// Gate and sanitize one raw recognizer answer. Exposed for tests and for callers that already hold an answer.
    public func judge(_ raw: String?, pdfText: String?) -> EquationRecoveryOutcome {
        guard let raw, let latex = LatexSanitizer.clean(raw) else { return .notAnEquation }
        switch GlyphGate.evaluate(latex: latex, pdfText: pdfText, thresholds: thresholds, canRender: canRender) {
        case .accepted(let basis): return .recovered(latex: latex, basis: basis)
        case .rejected(let reason): return .rejected(reason)
        }
    }

    /// Recognizes each candidate and reports every outcome through `onResult`, in completion order.
    /// Cancelled work is dropped without a report.
    public func run(
        _ candidates: [EquationCandidate],
        loadImage: @escaping @Sendable (String) -> Data?,
        onResult: @Sendable (EquationCandidate, EquationRecoveryOutcome) async -> Void
    ) async {
        var queue = candidates[...]
        var failuresInARow = 0
        await withTaskGroup(of: (EquationCandidate, EquationRecoveryOutcome)?.self) { group in
            var running = 0
            func fill(_ group: inout TaskGroup<(EquationCandidate, EquationRecoveryOutcome)?>) {
                while running < concurrency, failuresInARow < maxConsecutiveFailures, !Task.isCancelled,
                      let candidate = queue.popFirst() {
                    running += 1
                    group.addTask { await self.process(candidate, loadImage: loadImage) }
                }
            }
            fill(&group)
            while let finished = await group.next() {
                running -= 1
                if let (candidate, outcome) = finished {
                    if case .failed = outcome { failuresInARow += 1 } else { failuresInARow = 0 }
                    await onResult(candidate, outcome)
                }
                fill(&group)
            }
        }
    }

    private func process(_ candidate: EquationCandidate, loadImage: @Sendable (String) -> Data?) async -> (EquationCandidate, EquationRecoveryOutcome)? {
        if Task.isCancelled { return nil }
        guard let png = loadImage(candidate.imagePath), !png.isEmpty else { return (candidate, .imageUnavailable) }
        do {
            let raw = try await recognizer.latex(forEquationImage: png, pdfText: candidate.pdfText)
            if Task.isCancelled { return nil }
            return (candidate, judge(raw, pdfText: candidate.pdfText))
        } catch is CancellationError {
            return nil
        } catch {
            if Task.isCancelled { return nil }
            return (candidate, .failed(String(describing: type(of: error))))
        }
    }
}

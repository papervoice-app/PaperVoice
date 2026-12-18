import Foundation
import PaperModel
import Testing
@testable import EquationRecovery

/// Fake backend: answers from a table and records every call.
final class FakeRecognizer: EquationRecognizer, @unchecked Sendable {
    let id: String
    private let lock = NSLock()
    private var _calls: [String?] = []
    private var _active = 0
    private(set) var peak = 0
    let answer: @Sendable (Data) async throws -> String?

    init(id: String = "fake", answer: @escaping @Sendable (Data) async throws -> String?) {
        self.id = id; self.answer = answer
    }

    var calls: [String?] { lock.withLock { _calls } }

    func latex(forEquationImage png: Data, pdfText: String?) async throws -> String? {
        lock.withLock { _calls.append(pdfText); _active += 1; peak = max(peak, _active) }
        defer { lock.withLock { _active -= 1 } }
        try await Task.sleep(for: .milliseconds(20))
        return try await answer(png)
    }
}

struct Boom: Error {}

private func eq(_ n: Int, raw: String? = nil, latex: String? = nil, attempts: [String]? = nil, image: Bool = true) -> Block {
    Block(id: "b\(n)", kind: .equation(Equation(latex: latex, imagePath: image ? "img/eq\(n).png" : nil, rawText: raw, latexAttempts: attempts)))
}

private func pipeline(_ recognizer: FakeRecognizer, concurrency: Int = 2) -> EquationRecoveryPipeline {
    EquationRecoveryPipeline(recognizer: recognizer, concurrency: concurrency, canRender: { _ in true })
}

private actor Collector {
    var items: [(String, EquationRecoveryOutcome)] = []
    func add(_ c: EquationCandidate, _ o: EquationRecoveryOutcome) { items.append((c.blockID, o)) }
}

@Suite struct EquationRecoveryPipelineTests {
    // MARK: Equation model

    @Test func oldJSONDecodesNewFieldsAsNil() throws {
        let json = #"{"number":"(1)","imagePath":"img/eq1.png","rawText":"a = b"}"#
        let eq = try JSONDecoder().decode(Equation.self, from: Data(json.utf8))
        #expect(eq.latex == nil)
        #expect(eq.latexSource == nil)
        #expect(eq.latexAttempts == nil)
        #expect(eq.imagePath == "img/eq1.png")
    }

    @Test func newFieldsRoundTrip() throws {
        let original = Equation(latex: "a=b", imagePath: "img/eq1.png", latexSource: "gemini", latexAttempts: ["gemini"])
        let decoded = try JSONDecoder().decode(Equation.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
    }

    @Test func blockWithEquationRoundTripsThroughBlockKind() throws {
        let block = eq(1, raw: "a = b", attempts: ["fake"])
        let decoded = try JSONDecoder().decode(Block.self, from: JSONEncoder().encode(block))
        #expect(decoded == block)
    }

    // MARK: Skip logic

    @Test func candidatesSkipLatexAttemptedAndImagelessEquations() {
        let blocks = [
            eq(1, raw: "a"),
            eq(2, latex: "x"),
            eq(3, attempts: ["fake"]),
            eq(4, attempts: ["other"]),
            eq(5, image: false),
            Block(id: "p", kind: .paragraph([.text("hi")])),
        ]
        let ids = EquationRecoveryPipeline.candidates(in: blocks, recognizerID: "fake").map(\.blockID)
        #expect(ids == ["b1", "b4"])
    }

    @Test func freshlyReplacedContentIsEligibleAgain() {
        // replaceContents swaps in new Equation values, which carry no attempts.
        let attempted = [eq(1, attempts: ["fake"])]
        #expect(EquationRecoveryPipeline.candidates(in: attempted, recognizerID: "fake").isEmpty)
        let reimported = [eq(1)]
        #expect(EquationRecoveryPipeline.candidates(in: reimported, recognizerID: "fake").count == 1)
    }

    // MARK: Run

    @Test func recoversGatesAndRecordsAttempts() async {
        let recognizer = FakeRecognizer { png in
            switch String(decoding: png, as: UTF8.self) {
            case "img/eq1.png": return "$$ a = b + c $$"
            case "img/eq2.png": return "\\int_0^1 \\sin t \\, dt"   // does not match PDF text
            case "img/eq3.png": return "NONE"
            default: return nil
            }
        }
        let blocks = [eq(1, raw: "a = b + c (1)"), eq(2, raw: "x y z w"), eq(3, raw: "q")]
        let candidates = EquationRecoveryPipeline.candidates(in: blocks, recognizerID: "fake")
        let collector = Collector()
        await pipeline(recognizer).run(candidates, loadImage: { Data($0.utf8) }) { c, o in await collector.add(c, o) }
        let items = await collector.items.sorted { $0.0 < $1.0 }
        #expect(items.count == 3)
        #expect(items[0].1 == .recovered(latex: "a = b + c", basis: .glyphMatch(coverage: 1)))
        if case .rejected(.lowCoverage) = items[1].1 {} else { Issue.record("b2: \(items[1].1)") }
        #expect(items[2].1 == .notAnEquation)

        guard case .equation(let first) = blocks[0].kind else { return }
        let updated = first.applying(items[0].1, recognizerID: "fake")
        #expect(updated?.latex == "a = b + c")
        #expect(updated?.latexSource == "fake")
        #expect(updated?.imagePath == "img/eq1.png")
        #expect(updated?.latexAttempts == ["fake"])

        guard case .equation(let second) = blocks[1].kind else { return }
        let rejected = second.applying(items[1].1, recognizerID: "fake")
        #expect(rejected?.latex == nil)
        #expect(rejected?.latexAttempts == ["fake"])
        #expect(rejected?.needsRecovery(by: "fake") == false)
    }

    @Test func transientFailureLeavesEquationUntouched() {
        let e = Equation(imagePath: "img/eq1.png")
        #expect(e.applying(.failed("Boom"), recognizerID: "fake") == nil)
        #expect(e.needsRecovery(by: "fake"))
    }

    @Test func existingLatexIsNeverOverwritten() {
        let e = Equation(latex: "a", imagePath: "img/eq1.png")
        #expect(e.applying(.recovered(latex: "b", basis: .renderOnly), recognizerID: "fake") == nil)
    }

    @Test func concurrencyIsBounded() async {
        let recognizer = FakeRecognizer { _ in "a" }
        let blocks = (1...8).map { eq($0) }
        let candidates = EquationRecoveryPipeline.candidates(in: blocks, recognizerID: "fake")
        await pipeline(recognizer, concurrency: 2).run(candidates, loadImage: { Data($0.utf8) }) { _, _ in }
        #expect(recognizer.calls.count == 8)
        #expect(recognizer.peak <= 2)
        #expect(recognizer.peak >= 1)
    }

    @Test func stopsAfterConsecutiveFailures() async {
        let recognizer = FakeRecognizer { _ in throw Boom() }
        let candidates = EquationRecoveryPipeline.candidates(in: (1...10).map { eq($0) }, recognizerID: "fake")
        let collector = Collector()
        var p = pipeline(recognizer, concurrency: 1)
        p.maxConsecutiveFailures = 3
        await p.run(candidates, loadImage: { Data($0.utf8) }) { c, o in await collector.add(c, o) }
        #expect(recognizer.calls.count == 3)
        #expect(await collector.items.allSatisfy { if case .failed = $0.1 { true } else { false } })
    }

    @Test func missingImageIsRecordedNotRetried() async {
        let recognizer = FakeRecognizer { _ in "a" }
        let candidates = EquationRecoveryPipeline.candidates(in: [eq(1)], recognizerID: "fake")
        let collector = Collector()
        await pipeline(recognizer).run(candidates, loadImage: { _ in nil }) { c, o in await collector.add(c, o) }
        #expect(await collector.items.first?.1 == .imageUnavailable)
        #expect(recognizer.calls.isEmpty)
        #expect(Equation(imagePath: "x").applying(.imageUnavailable, recognizerID: "fake")?.latexAttempts == ["fake"])
    }

    @Test func cancellationStopsWithoutReports() async {
        let recognizer = FakeRecognizer { _ in
            try await Task.sleep(for: .seconds(5))
            return "a"
        }
        let candidates = EquationRecoveryPipeline.candidates(in: (1...6).map { eq($0) }, recognizerID: "fake")
        let collector = Collector()
        let p = pipeline(recognizer)
        let task = Task { await p.run(candidates, loadImage: { Data($0.utf8) }) { c, o in await collector.add(c, o) } }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await task.value
        #expect(await collector.items.isEmpty)
        #expect(recognizer.calls.count <= 2)
    }

    @Test func recognizerIsGivenThePDFText() async {
        let recognizer = FakeRecognizer { _ in "a = b" }
        let candidates = EquationRecoveryPipeline.candidates(in: [eq(1, raw: "a = b")], recognizerID: "fake")
        await pipeline(recognizer).run(candidates, loadImage: { Data($0.utf8) }) { _, _ in }
        #expect(recognizer.calls == ["a = b"])
    }
}

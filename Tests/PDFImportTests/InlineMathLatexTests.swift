import CoreGraphics
import Foundation
import PaperModel
import Testing
@testable import PDFImport

@Suite("LaTeX for formulas inside sentences")
struct InlineMathLatexTests {
    private func latex(_ pieces: (String, MathLevel)...) -> String? {
        InlineMathLatex.latex(from: pieces.map { .init(text: $0.0, level: $0.1) })
    }

    @Test("Subscripts and superscripts become LaTeX")
    func scripts() {
        #expect(latex(("S", .base), ("i", .sub)) == "S_{i}")
        #expect(latex(("𝐾", .base), ("𝑟 ", .sub), ("=", .base)) == "K_{r} =")
        #expect(latex(("ϑ", .base), ("1", .sub)) == #"\vartheta_{1}"#)
        #expect(latex(("N", .base), ("steps", .sub)) == #"N_{\text{steps}}"#)
        #expect(latex(("r", .base), ("+", .sup), ("i ", .sub)) == "r_{i}^{+}")
        #expect(latex(("S′", .base), ("i", .sub)) == #"S_{i}^{\prime}"#)
        #expect(latex(("t∈T:A", .base), ("t", .sub), (">0", .base)) == #"t\in T:A_{t} >0"#)
    }

    @Test("Unclear cases keep the plain text")
    func unclear() {
        #expect(latex(("x = y", .base)) == nil)                        // nothing raised or lowered
        #expect(latex(("∗∗", .sup), ("p", .base)) == nil)               // no letter to attach to
        #expect(latex(("=", .base), ("1", .sup)) == nil)                // part of a fraction
        #expect(latex(("λ", .base), ("12,13", .sup)) == nil)            // reference numbers
        #expect(latex(("x\u{FFFD}", .base), ("i", .sub)) == nil)        // unknown character
        #expect(latex(("S", .base), ("i", .unknown)) == nil)
        #expect(latex((#"\"#, .base), ("i", .sub)) == nil)
        #expect(latex(("model output x", .base), ("i", .sub)) == nil)   // prose
        #expect(latex(("hreshold ϑ", .base), ("2", .sub)) == nil)
    }

    private func inlines(_ spans: [(text: String, math: Bool, level: MathLevel)]) -> [Inline] {
        var x: CGFloat = 50
        let built = spans.map { span in
            defer { x += 20 }
            return ExtractedSpan(
                text: span.text, bounds: CGRect(x: x, y: 400, width: 20, height: 10),
                fontSize: span.level == .base ? 10 : 7, fontName: "F", isBold: false, isItalic: false,
                isMonospace: false, isMathFont: span.math,
                isSuperscript: span.level == .sup, isSubscript: span.level == .sub)
        }
        let line = ExtractedLine(
            id: 0, pageIndex: 0, text: built.map(\.text).joined(), spans: built,
            bounds: CGRect(x: 50, y: 398, width: x - 50, height: 13), fontSize: 10, fontName: "F",
            isBold: false, isRotated: false, insideGraphic: false)
        return InlineBuilder.buildInlines(from: [line], footnoteMarks: [:])
    }

    @Test("A variable in the text font joins its subscript, and no text is lost")
    func variableInTextFont() {
        let result = inlines([("and N", false, .base), ("steps ", false, .sub), ("counts all", false, .base)])
        #expect(result.contains(.math(latex: #"N_{\text{steps}}"#, fallbackText: "Nsteps")))
        #expect(result.first == .text("and "))
        let word = inlines([("if Similarity", false, .base), ("A", false, .sub), (" holds", false, .base)])
        #expect(word.contains(.math(latex: #"\mathrm{Similarity}_{A}"#, fallbackText: "SimilarityA")))
    }

    @Test("Words and reference numbers are not turned into formulas")
    func proseStaysProse() {
        for spans in [
            [("the method", false, .base), ("2", false, .sup), (" works", false, .base)],
            [("less CO", false, .base), ("2", false, .sub), (" now", false, .base)],
            [("vitamin C", false, .base), ("14", false, .sup), (" works", false, .base)],
        ] as [[(text: String, math: Bool, level: MathLevel)]] {
            let hasMath = inlines(spans).contains { if case .math = $0 { return true }; return false }
            #expect(!hasMath)
        }
    }

    @Test("A formula keeps the space after it and gives back words caught with it")
    func spacesAndWords() {
        let spaced = inlines([("on ", false, .base), ("S", true, .base), ("i ", true, .sub), ("and more", false, .base)])
        #expect(spaced == [.text("on "), .math(latex: "S_{i}", fallbackText: "Si"), .text(" and more")])
        let caught = inlines([("S", true, .base), ("v", true, .sub), (") exhibit ", true, .base), ("bugs", false, .base)])
        #expect(caught == [.math(latex: "S_{v}", fallbackText: "Sv"), .text(") exhibit bugs")])
        let middle = inlines([
            ("(E", true, .base), ("t", true, .sub), ("); actions per file (E", true, .base), ("t", true, .sub),
            ("/A", true, .base), ("t", true, .sub), ("); and more", true, .base),
        ])
        #expect(middle == [
            .math(latex: "(E_{t} )", fallbackText: "(Et)"), .text("; actions per file "),
            .math(latex: "(E_{t} /A_{t} )", fallbackText: "(Et/At)"), .text("; and more"),
        ])
        let word = inlines([("the threshold ϑ", true, .base), ("2 ", true, .sub), ("is", false, .base)])
        #expect(word == [.text("the threshold "), .math(latex: #"\vartheta_{2}"#, fallbackText: "ϑ2"), .text(" is")])
        let plain = inlines([("p ", true, .base), ("is", false, .base)])
        #expect(plain == [.math(latex: nil, fallbackText: "p"), .text(" is")])
    }

    /// Letters at (x, size, baseline) as a PDF line whose spans all share one box, as PDFKit reports them.
    private func levels(_ letters: [(x: CGFloat, size: CGFloat, y: CGFloat)]) -> [MathLevel?] {
        var spans = letters.map {
            ExtractedSpan(
                text: "a", bounds: CGRect(x: $0.x, y: 98, width: 5, height: 11), fontSize: 10, fontName: "F",
                isBold: false, isItalic: false, isMonospace: false, isMathFont: true,
                isSuperscript: false, isSubscript: false, pointSize: $0.size)
        }
        let ops = letters.map {
            ExtractedTextOp(baseFont: "F", fontSize: $0.size, position: CGPoint(x: $0.x, y: $0.y), angle: 0)
        }
        var stack = TextExtractor.ScriptStack()
        TextExtractor.assignOwnBaselines(&spans, textOps: ops, stack: &stack)
        TextExtractor.assignMathLevels(&spans)
        return spans.map(\.mathLevel)
    }

    @Test("Raised and lowered letters are told apart, also when printed one above the other")
    func levelsFromOperators() {
        #expect(levels([(50, 10, 100), (56, 7, 98.5), (62, 10, 100)]) == [.base, .sub, .base])
        #expect(levels([(50, 10, 100), (56, 7, 103.6), (56, 7, 97.5), (62, 10, 100)]) == [.base, .sup, .sub, .base])
        #expect(levels([(50, 10, 100), (56, 7, 100)]) == [.base, .unknown])
        #expect(levels([(50, 10, 100), (56, 10, 100)]) == [.base, .base])
    }
}

import Testing
@testable import EquationRecovery

@Suite struct GlyphGateTests {
    private func verdict(_ latex: String, _ pdf: String?, render: Bool = true) -> GlyphGate.Verdict {
        GlyphGate.evaluate(latex: latex, pdfText: pdf, canRender: { _ in render })
    }

    @Test func acceptsSimpleMatch() {
        #expect(verdict("E = mc^{2}", "E = mc2").isAccepted)
    }

    @Test func mapsGreekLettersFromCommandsToUnicode() {
        #expect(verdict("\\alpha + \\beta = \\gamma", "α + β = γ").isAccepted)
        // Variant forms fold together: \epsilon vs ϵ, \varphi vs ϕ.
        #expect(verdict("\\varepsilon \\varphi", "ϵ ϕ").isAccepted)
    }

    @Test func acceptsSumsAndIntegrals() {
        #expect(verdict("\\sum_{i=1}^{n} x_i \\leq \\int_0^1 f(t)\\,dt", "∑ i=1 n xi ≤ ∫ 0 1 f(t)dt").isAccepted)
    }

    @Test func ignoresSpacingFontAndSizingCommands() {
        let latex = "\\left( \\mathbf{W} \\, \\mathrm{x} \\right) \\quad \\displaystyle \\frac{a}{b}"
        let bag = GlyphGate.SymbolBag(latex: latex)
        #expect(bag.counts == ["W": 1, "x": 1, "a": 1, "b": 1])
    }

    @Test func fractionsCountOperandsOnly() {
        #expect(verdict("\\frac{a+b}{c}", "a + b c").isAccepted)
        #expect(verdict("\\frac{a+b}{c}", "a+b / c").isAccepted)
    }

    @Test func namedFunctionsContributeLetters() {
        let bag = GlyphGate.SymbolBag(latex: "\\sin x")
        #expect(bag.counts == ["s": 1, "i": 1, "n": 1, "x": 1])
        #expect(verdict("\\operatorname{softmax}(z_i)", "softmax(zi)").isAccepted)
    }

    @Test func dropsTagLabelAndHorizontalSpaceArguments() {
        let bag = GlyphGate.SymbolBag(latex: "a = b \\tag{12} \\label{eq:7} \\hspace{3em} \\textcolor{red}{c}")
        #expect(bag.counts == ["a": 1, "=": 1, "b": 1, "c": 1])
    }

    @Test func arrayColumnSpecIsNotDrawn() {
        let bag = GlyphGate.SymbolBag(latex: "\\begin{array}{cc} a & b \\end{array}")
        #expect(bag.counts == ["a": 1, "b": 1])
    }

    @Test func trailingEquationNumberInPDFTextIsIgnored() {
        #expect(verdict("a = b + c", "a = b + c (14)").isAccepted)
        let bag = GlyphGate.pdfSymbols("a = b (3.1)", thresholds: .init())
        #expect(bag?.counts["3"] == nil)
    }

    @Test func normalizesMathAlphanumericsAndMinus() {
        // PDF text layers often use U+1D465 (math italic x) and U+2212 (minus).
        #expect(verdict("x - y", "𝑥 − 𝑦").isAccepted)
    }

    @Test func rejectsLatexForADifferentEquation() {
        let v = verdict("\\int_0^\\infty e^{-x^2} dx = \\frac{\\sqrt{\\pi}}{2}", "L = Σ ηt wk ŷ")
        #expect(!v.isAccepted)
        if case .rejected(.lowCoverage) = v {} else { Issue.record("expected lowCoverage, got \(v)") }
    }

    @Test func rejectsWildlyLongerLatex() {
        let long = "a + b = c + " + String(repeating: "\\alpha \\beta \\gamma \\delta ", count: 6)
        let v = verdict(long, "a + b = c")
        if case .rejected(.tooLong) = v {} else { Issue.record("expected tooLong, got \(v)") }
    }

    @Test func coverageThresholdIsSixtyPercent() {
        // PDF has 5 symbols: a b c d e. LaTeX has 3 of them (60%): accepted. With 2 (40%): rejected.
        #expect(verdict("a b c", "abcde").isAccepted)
        #expect(!verdict("a b", "abcde").isAccepted)
    }

    @Test func multisetCountsRepeats() {
        // PDF has four x's; LaTeX only one x, so 1/5 coverage.
        #expect(!verdict("x y", "x x x x y").isAccepted)
        #expect(verdict("x x x x y", "x x x x y").isAccepted)
    }

    @Test func garbagePDFTextFallsBackToRendering() {
        let privateUse = "\u{E001}\u{E002}\u{E003}\u{E004}"
        #expect(verdict("a = b", privateUse, render: true) == .accepted(.renderOnly))
        #expect(verdict("a = b", privateUse, render: false) == .rejected(.notRenderable))
        #expect(verdict("a = b", "\u{FFFD}\u{FFFD}\u{FFFD}", render: true) == .accepted(.renderOnly))
    }

    @Test func emptyOrTinyPDFTextFallsBackToRendering() {
        #expect(verdict("a = b", nil) == .accepted(.renderOnly))
        #expect(verdict("a = b", "   ") == .accepted(.renderOnly))
        #expect(verdict("a = b", "x") == .accepted(.renderOnly))
        #expect(verdict("a = b", "", render: false) == .rejected(.notRenderable))
    }

    @Test func emptyLatexIsRejected() {
        #expect(verdict("", "a = b") == .rejected(.emptyLatex))
        #expect(verdict("\\quad \\,", "a = b") == .rejected(.emptyLatex))
    }

    @Test func glyphMatchDoesNotRequireRendering() {
        #expect(verdict("a = b", "a = b", render: false).isAccepted)
    }
}

@Suite struct LatexSanitizerTests {
    @Test func stripsDelimitersFencesAndTags() {
        #expect(LatexSanitizer.clean("$$ a = b $$") == "a = b")
        #expect(LatexSanitizer.clean("\\[ a = b \\]") == "a = b")
        #expect(LatexSanitizer.clean("```latex\na = b \\tag{3}\n```") == "a = b")
        #expect(LatexSanitizer.clean("\\begin{equation} a = b \\label{x} \\end{equation}") == "a = b")
    }

    @Test func noneAndEmptyMeanNoEquation() {
        #expect(LatexSanitizer.clean("NONE") == nil)
        #expect(LatexSanitizer.clean(" none. ") == nil)
        #expect(LatexSanitizer.clean("`NONE`") == nil)
        #expect(LatexSanitizer.clean("  ") == nil)
    }

    @Test func keepsPlainLatexUntouched() {
        #expect(LatexSanitizer.clean("\\frac{a}{b}") == "\\frac{a}{b}")
    }
}

import Foundation
import Testing
@testable import SpeechScript

@Suite("Spoken maths characters")
struct MathSpeechTests {
    @Test("Escaped characters in LaTeX are spoken", arguments: [
        (#"33.3\%"#, "33.3 percent"),
        (#"p = 5\%"#, "p equals 5 percent"),
        (#"\text{gain of 5\%}"#, "gain of 5 percent"),
        ("\\#TP", "number of T P"),
        ("\\#3", "number 3"),
        (#"\$5"#, "$5"),
    ])
    func escapedCharacters(latex: String, spoken: String) {
        #expect(TextNormalizer.normalize(LatexSpeech.verbalize(latex)) == spoken)
    }

    @Test("An unescaped percent sign still starts a comment")
    func latexComment() {
        #expect(LatexSpeech.verbalize("x % note") == "x")
    }

    @Test("Maths letters from PDFs are spoken like plain ones", arguments: [
        ("𝐾𝑟", "Kr"),
        ("𝜌", "rho"),
        ("𝜌=0.33", "rho=0.33"),
        ("ϑ1", "theta 1"),
        ("∆", "Delta"),
        ("ℓ", "l"),
        ("α-helix", "alpha-helix"),
        ("5 μm", "5 μm"),
        ("5 µm", "5 μm"),
        ("λόγος", "λόγος"),
        ("café", "café"),
    ])
    func mathLetters(text: String, spoken: String) {
        #expect(TextNormalizer.normalize(text) == spoken)
    }
}

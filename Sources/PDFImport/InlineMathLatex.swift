import Foundation

/// Builds simple LaTeX for a formula inside a sentence from its raised and lowered letters.
///
/// A PDF only says which characters are printed where, so "r" with a raised "+" and a lowered "i"
/// used to come out as "r+i". This writes `r_{i}^{+}`, which the reader can draw and the voice can
/// read. It returns nil for anything it is not sure about, and the plain text is used instead.
enum InlineMathLatex {
    struct Piece {
        var text: String
        var level: MathLevel
    }

    static func latex(from pieces: [Piece]) -> String? {
        guard pieces.contains(where: { $0.level == .sub || $0.level == .sup }) else { return nil }
        var out = ""
        var sub = ""
        var sup = ""
        var canTakeScript = false   // the last thing written is a letter, digit or closing bracket

        func flushScripts() {
            if !sub.isEmpty { out += "_{\(sub)}" }
            if !sup.isEmpty { out += "^{\(sup)}" }
            sub = ""
            sup = ""
        }

        for piece in pieces {
            if piece.level == .unknown { return nil }
            let text = plain(piece.text)
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushScripts()
                canTakeScript = false
                continue
            }
            if piece.level == .base {
                flushScripts()
                // A prime at the end belongs with the scripts that follow it: S′ᵢ is S_{i}^{\prime}.
                let body = trimmed.last.map(isPrime) == true ? String(trimmed.dropLast()) : trimmed
                guard let converted = convert(body, wordCommand: "mathrm") else { return nil }
                if !out.isEmpty, !converted.isEmpty { out += " " }
                out += converted
                if body.count < trimmed.count {
                    guard !out.isEmpty else { return nil }
                    sup = #"\prime"#
                }
                canTakeScript = text.last?.isWhitespace == false && takesScript(body.last)
            } else {
                guard canTakeScript, text.first?.isWhitespace == false,
                      let converted = convert(trimmed, wordCommand: "text") else { return nil }
                if piece.level == .sup, isCitationList(trimmed) { return nil }
                if piece.level == .sup {
                    sup += converted
                } else {
                    sub += converted
                }
                if text.last?.isWhitespace == true {
                    flushScripts()
                    canTakeScript = false
                }
            }
        }
        flushScripts()
        return out
    }

    enum Segment {
        case text(String)
        case formula([Piece])
    }

    /// Separates formulas from the words caught in the same run: PDFs often draw "S_v) exhibit" in
    /// one go. No character is lost or moved. A run that gives no LaTeX either way is returned whole.
    static func segments(of pieces: [Piece]) -> [Segment] {
        guard pieces.contains(where: { $0.level == .sub || $0.level == .sup }) else { return [.formula(pieces)] }
        var segments: [Segment] = []
        var formula: [Piece] = []

        func addText(_ text: String) {
            guard !text.isEmpty else { return }
            if case .text(let previous)? = segments.last {
                segments[segments.count - 1] = .text(previous + text)
            } else {
                segments.append(.text(text))
            }
        }
        /// Ends the formula and returns what is left of `next` after closing its brackets.
        func endFormula(before next: String) -> String {
            var next = next
            var open = 0
            for char in formula.map(\.text).joined() { open += char == "(" ? 1 : char == ")" ? -1 : 0 }
            while open > 0, next.first == ")" {
                formula.append(.init(text: ")", level: .base))
                next.removeFirst()
                open -= 1
            }
            var tail = ""
            while let last = formula.last, last.level == .base {
                let kept = String(last.text.reversed().drop { $0.isWhitespace || ".,;:".contains($0) }.reversed())
                tail = String(last.text.dropFirst(kept.count)) + tail
                formula.removeLast()
                if !kept.isEmpty {
                    formula.append(.init(text: kept, level: .base))
                    break
                }
            }
            if !formula.isEmpty { segments.append(.formula(formula)) }
            formula = []
            addText(tail)
            return next
        }

        for (i, piece) in pieces.enumerated() {
            let takesScript = i + 1 < pieces.count && pieces[i + 1].level != .base
            guard piece.level == .base, let prose = proseRange(in: piece.text, beforeScript: takesScript) else {
                formula.append(piece)
                continue
            }
            let head = String(piece.text[..<prose.lowerBound])
            if !head.isEmpty { formula.append(.init(text: head, level: .base)) }
            addText(endFormula(before: String(piece.text[prose])))
            let rest = String(piece.text[prose.upperBound...])
            if !rest.isEmpty { formula.append(.init(text: rest, level: .base)) }
        }
        _ = endFormula(before: "")

        let hasLatex = segments.contains { if case .formula(let run) = $0 { return latex(from: run) != nil }; return false }
        return hasLatex ? segments : [.formula(pieces)]
    }

    private static let proseWord = try! NSRegularExpression(
        pattern: #"(?<![^\s.,;:)\]}(])(?:[A-Za-z][a-z]{2,}|(?i:is|it|of|or|to|in|on|as|at|by|an|we|be|if|so))(?=[\s.,;:)-]|$)"#)

    /// From the first ordinary word to the last one, with the spaces and punctuation around them.
    private static func proseRange(in text: String, beforeScript: Bool) -> Range<String.Index>? {
        // The end of a split word ("samp" + "le "), alone in its span.
        if text.range(of: #"^[a-z]{2,}\s+$"#, options: .regularExpression) != nil,
           !functions.contains(text.trimmingCharacters(in: .whitespaces)) {
            return text.startIndex..<text.endIndex
        }
        let words = proseWord.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text) }
            .filter { !functions.contains(String(text[$0])) && !(beforeScript && $0.upperBound == text.endIndex) }
        guard var start = words.first?.lowerBound, var end = words.last?.upperBound else { return nil }
        while start > text.startIndex {
            let previous = text.index(before: start)
            guard text[previous].isWhitespace || ".,;:)".contains(text[previous]) else { break }
            start = previous
        }
        while end < text.endIndex, text[end].isWhitespace || ".,;:-".contains(text[end]) { end = text.index(after: end) }
        return start..<end
    }

    /// "12,13" or "4–6" raised after a formula is a list of references, not a power.
    private static func isCitationList(_ text: String) -> Bool {
        text.range(of: #"^\d+(?:\s*[,–-]\s*\d+)+$"#, options: .regularExpression) != nil
    }

    private static func isPrime(_ char: Character) -> Bool { char == "′" || char == "'" }

    private static func takesScript(_ char: Character?) -> Bool {
        guard let char else { return false }
        return char.isLetter || char.isNumber || ")]}|".contains(char)
    }

    /// Maths letters (𝐾, 𝜌, ϑ) as plain ones; everything else unchanged.
    private static func plain(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x1D400...0x1D7FF, 0x210A...0x2113:
                out.append(contentsOf: String(scalar).precomposedStringWithCompatibilityMapping.unicodeScalars)
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// Nil when a character has no known LaTeX form.
    private static func convert(_ text: String, wordCommand: String) -> String? {
        var parts: [String] = []
        var word = ""
        var afterSpace = false
        var afterLongWord = false

        func flushWord() {
            guard !word.isEmpty else { return }
            if functions.contains(word) {
                parts.append("\\\(word)")
            } else {
                parts.append(word.count >= 3 ? "\\\(wordCommand){\(word)}" : word)
            }
            afterLongWord = word.count >= 2 && !functions.contains(word)
            word = ""
        }

        for char in text {
            if char.isASCII, char.isLetter {
                // Two words side by side are prose that slipped into the formula.
                if word.isEmpty, afterSpace, afterLongWord { return nil }
                word.append(char)
                afterSpace = false
                continue
            }
            flushWord()
            if char.isLetter, afterSpace, afterLongWord { return nil }
            if char.isWhitespace {
                afterSpace = true
                continue
            }
            if char == "(", afterSpace, afterLongWord { return nil }
            afterSpace = false
            afterLongWord = false
            if char.isASCII, char.isNumber || "+-=<>()[]|,.;:/!".contains(char) {
                parts.append(String(char))
            } else if let command = symbols[char] {
                parts.append(command)
            } else {
                return nil
            }
        }
        flushWord()

        // A command needs a space before a following letter; digits and the rest can touch.
        var out = ""
        for part in parts {
            if out.range(of: #"\\[A-Za-z]+$"#, options: .regularExpression) != nil, part.first?.isLetter == true {
                out += " "
            }
            out += part
        }
        return out
    }

    private static let functions: Set<String> = [
        "log", "ln", "exp", "sin", "cos", "tan", "max", "min", "arg", "det", "dim", "lim", "sup", "inf",
    ]

    private static let symbols: [Character: String] = [
        "α": #"\alpha"#, "β": #"\beta"#, "γ": #"\gamma"#, "δ": #"\delta"#, "ε": #"\varepsilon"#,
        "ϵ": #"\epsilon"#, "ζ": #"\zeta"#, "η": #"\eta"#, "θ": #"\theta"#, "ϑ": #"\vartheta"#,
        "ι": #"\iota"#, "κ": #"\kappa"#, "λ": #"\lambda"#, "μ": #"\mu"#, "ν": #"\nu"#, "ξ": #"\xi"#,
        "π": #"\pi"#, "ρ": #"\rho"#, "σ": #"\sigma"#, "τ": #"\tau"#, "υ": #"\upsilon"#,
        "φ": #"\varphi"#, "ϕ": #"\phi"#, "χ": #"\chi"#, "ψ": #"\psi"#, "ω": #"\omega"#,
        "Γ": #"\Gamma"#, "Δ": #"\Delta"#, "∆": #"\Delta"#, "Θ": #"\Theta"#, "Λ": #"\Lambda"#,
        "Ξ": #"\Xi"#, "Π": #"\Pi"#, "Σ": #"\Sigma"#, "Φ": #"\Phi"#, "Ψ": #"\Psi"#, "Ω": #"\Omega"#,
        "ℓ": #"\ell"#, "∈": #"\in"#, "∉": #"\notin"#, "∀": #"\forall"#, "∃": #"\exists"#,
        "≈": #"\approx"#, "≤": #"\leq"#, "≥": #"\geq"#, "≠": #"\neq"#, "≻": #"\succ"#, "≺": #"\prec"#,
        "∼": #"\sim"#, "→": #"\to"#, "←": #"\leftarrow"#, "∇": #"\nabla"#, "∂": #"\partial"#,
        "∞": #"\infty"#, "±": #"\pm"#, "×": #"\times"#, "÷": #"\div"#, "·": #"\cdot"#, "∪": #"\cup"#,
        "∩": #"\cap"#, "⊆": #"\subseteq"#, "⊂": #"\subset"#, "∅": #"\emptyset"#, "∑": #"\sum"#,
        "∏": #"\prod"#, "∣": #"\mid"#, "⟨": #"\langle"#, "⟩": #"\rangle"#, "…": #"\ldots"#,
        "−": "-", "∗": "*", "*": "*", "′": #"\prime"#, "'": #"\prime"#,
        "{": #"\{"#, "}": #"\}"#, "#": #"\#"#, "%": #"\%"#, "&": #"\&"#, "$": #"\$"#,
    ]
}

import Foundation

/// Decides whether recovered LaTeX plausibly belongs to a PDF equation, by comparing the glyphs the PDF's own
/// text layer holds with the symbols the LaTeX would draw. Pure: no I/O, no rendering. The caller supplies
/// `canRender` (SwiftMath in the app) for the fallback used when the PDF text is empty or garbage.
public enum GlyphGate {
    public struct Thresholds: Sendable, Equatable {
        /// Share of the PDF's symbols (as a multiset) that must also appear in the LaTeX.
        public var minCoverage = 0.6
        /// LaTeX may hold at most this multiple of the PDF's symbol count...
        public var maxLengthRatio = 3.0
        /// ...but always at least this many extra symbols, so very short equations are not rejected for one `\\frac`.
        public var lengthSlack = 6
        /// PDF text with fewer significant symbols than this is treated as unusable.
        public var minPDFSymbols = 2
        /// PDF text whose private-use or replacement glyph share is above this is treated as garbage.
        public var maxGarbageShare = 0.25
        public init() {}
    }

    public enum Basis: Sendable, Equatable {
        case glyphMatch(coverage: Double)
        /// PDF text was empty or garbage, so the LaTeX was accepted because it renders.
        case renderOnly
    }

    public enum Rejection: Sendable, Equatable {
        case emptyLatex
        case lowCoverage(Double)
        case tooLong(ratio: Double)
        case notRenderable
    }

    public enum Verdict: Sendable, Equatable {
        case accepted(Basis)
        case rejected(Rejection)
        public var isAccepted: Bool { if case .accepted = self { return true } else { return false } }
    }

    public static func evaluate(
        latex: String,
        pdfText: String?,
        thresholds: Thresholds = .init(),
        canRender: (String) -> Bool
    ) -> Verdict {
        let trimmed = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        let latexSymbols = SymbolBag(latex: trimmed)
        guard !trimmed.isEmpty, latexSymbols.total > 0 else { return .rejected(.emptyLatex) }

        let pdf = pdfSymbols(pdfText, thresholds: thresholds)
        guard let pdf else {
            return canRender(trimmed) ? .accepted(.renderOnly) : .rejected(.notRenderable)
        }

        let limit = max(thresholds.maxLengthRatio * Double(pdf.total), Double(pdf.total + thresholds.lengthSlack))
        if Double(latexSymbols.total) > limit {
            return .rejected(.tooLong(ratio: Double(latexSymbols.total) / Double(pdf.total)))
        }
        var matched = 0
        for (symbol, count) in pdf.counts { matched += min(count, latexSymbols.counts[symbol] ?? 0) }
        let coverage = Double(matched) / Double(pdf.total)
        return coverage >= thresholds.minCoverage ? .accepted(.glyphMatch(coverage: coverage)) : .rejected(.lowCoverage(coverage))
    }

    /// The PDF symbol multiset, or nil when the text is empty or unusable (so the render-only fallback applies).
    static func pdfSymbols(_ text: String?, thresholds: Thresholds) -> SymbolBag? {
        guard var text, !text.isEmpty else { return nil }
        // A trailing equation number such as "(12)" is not part of the equation.
        text = text.replacingOccurrences(of: #"\s*\(\s*\d+(?:\.\d+)*[a-z]?\s*\)\s*$"#, with: "", options: .regularExpression)
        let normalized = text.precomposedStringWithCompatibilityMapping
        var visible = 0, garbage = 0
        for scalar in normalized.unicodeScalars where !scalar.properties.isWhitespace {
            visible += 1
            if isGarbage(scalar) { garbage += 1 }
        }
        guard visible > 0, Double(garbage) / Double(visible) <= thresholds.maxGarbageShare else { return nil }
        let bag = SymbolBag(text: normalized)
        return bag.total >= thresholds.minPDFSymbols ? bag : nil
    }

    static func isGarbage(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0xE000...0xF8FF, 0xF0000...0xFFFFD, 0x100000...0x10FFFD, 0xFFFD: return true
        default: return scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .unassigned
        }
    }

    /// Multiset of significant symbols: letters, digits and math operators; brackets, spacing, scripts and
    /// punctuation are ignored because the two sides draw them differently.
    struct SymbolBag: Equatable {
        var counts: [Character: Int] = [:]
        var total = 0

        mutating func add(_ c: Character) { counts[c, default: 0] += 1; total += 1 }

        init(text: String) {
            for scalar in text.unicodeScalars { if let c = SymbolTable.fold(scalar) { add(c) } }
        }

        init(latex: String) {
            let s = Array(latex.unicodeScalars)
            var i = 0
            while i < s.count {
                let c = s[i]
                switch c {
                case "\\":
                    i += 1
                    guard i < s.count else { break }
                    var name = String(s[i])
                    if s[i].properties.isAlphabetic, s[i].isASCII {
                        var j = i
                        while j < s.count, s[j].isASCII, s[j].properties.isAlphabetic { j += 1 }
                        name = String(String.UnicodeScalarView(s[i..<j]))
                        i = j
                    } else {
                        i += 1
                    }
                    if SymbolTable.skipsArgument.contains(name) {
                        var groups = SymbolTable.extraGroups[name, default: 0] + 1
                        // `\begin{array}{cc}`: the column spec is not drawn either.
                        if name == "begin", Self.environment(in: s, from: i).map({ ["array", "tabular"].contains($0) }) == true { groups += 1 }
                        i = Self.skipGroups(in: s, from: i, count: groups)
                    } else if let mapped = SymbolTable.commands[name] {
                        add(mapped)
                    } else if SymbolTable.functionNames.contains(name) {
                        for ch in name { add(ch) }
                    }
                    continue
                case "%":
                    while i < s.count, s[i] != "\n" { i += 1 }
                    continue
                default:
                    if let folded = SymbolTable.fold(c) { add(folded) }
                }
                i += 1
            }
        }

        private static func environment(in s: [Unicode.Scalar], from start: Int) -> String? {
            guard start < s.count, s[start] == "{", let end = s[start...].firstIndex(of: "}") else { return nil }
            return String(String.UnicodeScalarView(s[(start + 1)..<end]))
        }

        /// Skips whitespace, then `count` brace groups, returning the index after them.
        private static func skipGroups(in s: [Unicode.Scalar], from start: Int, count: Int) -> Int {
            var i = start, remaining = count
            while remaining > 0 {
                while i < s.count, s[i].properties.isWhitespace { i += 1 }
                guard i < s.count, s[i] == "{" else { break }
                var depth = 0
                while i < s.count {
                    if s[i] == "{" { depth += 1 } else if s[i] == "}" { depth -= 1; if depth == 0 { i += 1; break } }
                    i += 1
                }
                remaining -= 1
            }
            return i
        }
    }
}

/// Symbol folding shared by both sides of the gate.
enum SymbolTable {
    /// Folds one scalar to the symbol it counts as, or nil when it is not significant.
    static func fold(_ scalar: Unicode.Scalar) -> Character? {
        if let mapped = unicodeFolds[scalar.value] { return mapped }
        let props = scalar.properties
        if scalar.isASCII {
            if props.isAlphabetic { return Character(scalar) }
            if (0x30...0x39).contains(scalar.value) { return Character(scalar) }
            switch scalar { case "+", "=", "<", ">", "-": return Character(scalar); default: return nil }
        }
        switch props.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter, .modifierLetter, .decimalNumber:
            return Character(scalar)
        case .mathSymbol:
            return skippedMath.contains(scalar.value) ? nil : Character(scalar)
        default:
            return nil
        }
    }

    /// Math symbols that carry no glyph of their own to match.
    static let skippedMath: Set<UInt32> = [0x7C, 0x7E, 0x2223, 0x2225, 0x2044, 0x2061, 0x2062, 0x2063, 0x2064, 0x2308, 0x2309]

    static let unicodeFolds: [UInt32: Character] = [
        0x2212: "-", 0x2013: "-", 0x2014: "-", 0x2010: "-", 0x2011: "-",
        0x2217: "*", 0x2A: "*", 0x2219: "·", 0x22C5: "·", 0xB7: "·",
        0x3F5: "ε", 0x3B5: "ε", 0x3D5: "φ", 0x3C6: "φ", 0x3D1: "θ", 0x3B8: "θ", 0x3F1: "ρ", 0x3C1: "ρ",
        0x3C2: "σ", 0x3C3: "σ", 0x3D6: "π", 0x3C0: "π", 0x3F0: "κ", 0x3BA: "κ", 0x3F4: "Θ", 0x3B9: "ι",
        0x2113: "ℓ", 0x131: "i", 0x237: "j",
        0x2264: "≤", 0x2A7D: "≤", 0x2265: "≥", 0x2A7E: "≥", 0x2260: "≠",
        0x2192: "→", 0x27F6: "→", 0x21A6: "→",
    ]

    /// Commands whose brace argument is not drawn (or is not content).
    static let skipsArgument: Set<String> = [
        "begin", "end", "label", "tag", "ref", "eqref", "hspace", "vspace", "mkern", "mskip", "kern", "hskip",
        "color", "textcolor", "phantom", "hphantom", "vphantom", "fontsize", "rule", "cite",
    ]
    /// `\textcolor{red}{x}` keeps its second group; `\begin{array}{cc}` is handled by also skipping a column spec.
    static let extraGroups: [String: Int] = ["fontsize": 1, "rule": 1]

    static let functionNames: Set<String> = [
        "sin", "cos", "tan", "cot", "sec", "csc", "sinh", "cosh", "tanh", "arcsin", "arccos", "arctan",
        "log", "ln", "lg", "exp", "max", "min", "sup", "inf", "lim", "liminf", "limsup", "det", "dim", "gcd",
        "arg", "deg", "ker", "hom", "Pr", "mod", "bmod", "pmod",
    ]

    static let commands: [String: Character] = {
        var m: [String: Character] = [
            "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "varepsilon": "ε", "zeta": "ζ",
            "eta": "η", "theta": "θ", "vartheta": "θ", "iota": "ι", "kappa": "κ", "varkappa": "κ", "lambda": "λ",
            "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π", "varpi": "π", "rho": "ρ", "varrho": "ρ", "sigma": "σ",
            "varsigma": "σ", "tau": "τ", "upsilon": "υ", "phi": "φ", "varphi": "φ", "chi": "χ", "psi": "ψ",
            "omega": "ω", "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π",
            "Sigma": "Σ", "Upsilon": "Υ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
            "sum": "∑", "prod": "∏", "coprod": "∐", "int": "∫", "iint": "∫", "iiint": "∫", "oint": "∮",
            "partial": "∂", "nabla": "∇", "infty": "∞", "sqrt": "√", "ell": "ℓ", "hbar": "ℏ", "imath": "i", "jmath": "j",
            "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠", "ne": "≠", "approx": "≈", "sim": "∼",
            "simeq": "≃", "cong": "≅", "equiv": "≡", "propto": "∝", "ll": "≪", "gg": "≫", "doteq": "≐",
            "in": "∈", "notin": "∉", "ni": "∋", "subset": "⊂", "subseteq": "⊆", "supset": "⊃", "supseteq": "⊇",
            "cup": "∪", "cap": "∩", "setminus": "∖", "emptyset": "∅", "varnothing": "∅",
            "to": "→", "rightarrow": "→", "longrightarrow": "→", "mapsto": "→", "leftarrow": "←",
            "leftrightarrow": "↔", "Rightarrow": "⇒", "Leftarrow": "⇐", "Leftrightarrow": "⇔", "iff": "⇔", "implies": "⇒",
            "times": "×", "cdot": "·", "pm": "±", "mp": "∓", "div": "÷", "ast": "*", "star": "⋆", "circ": "∘",
            "otimes": "⊗", "oplus": "⊕", "odot": "⊙", "wedge": "∧", "vee": "∨", "neg": "¬", "lnot": "¬",
            "forall": "∀", "exists": "∃", "top": "⊤", "bot": "⊥", "dagger": "†", "perp": "⊥", "angle": "∠",
            "aleph": "ℵ", "Re": "ℜ", "Im": "ℑ", "wp": "℘", "triangle": "△", "prime": "′",
        ]
        m["ge"] = "≥"
        return m
    }()
}

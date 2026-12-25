import Foundation

/// Turns the special letters PDFs use in formulas into text a voice can say.
///
/// Many PDFs store maths letters as separate Unicode characters (𝜌, 𝐾, ϑ). Voices skip most of the
/// Greek ones without a sound, so they become plain letters first and Greek letters become names.
enum MathLetters {
    static func spoken(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value >= 0x80 }) else { return text }
        return nameGreekLetters(in: plain(text))
    }

    /// "𝐾𝑟" -> "Kr", "𝜌" -> "ρ", "ϑ" -> "θ", "ℓ" -> "l". Other characters stay as they are.
    static func plain(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isVariant) else { return text }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == "\u{2206}" {
                out.append("Δ")   // INCREMENT has no compatibility mapping
            } else if isVariant(scalar) {
                out.append(contentsOf: String(scalar).precomposedStringWithCompatibilityMapping.unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    private static func isVariant(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1D400...0x1D7FF: true                             // mathematical alphanumerics
        case 0x03D1, 0x03D5, 0x03D6, 0x03F0, 0x03F1, 0x03F5: true // ϑ ϕ ϖ ϰ ϱ ϵ
        case 0x00B5, 0x2206: true                                // micro sign, increment
        case 0x2102, 0x210A...0x2113, 0x2115, 0x2119...0x211D, 0x2124, 0x2128,
             0x212C, 0x212D, 0x212F...0x2131, 0x2133, 0x2134: true // ℂ ℓ ℕ ℝ ℒ …
        default: false
        }
    }

    private static let greekNames: [Character: String] = [
        "α": "alpha", "β": "beta", "γ": "gamma", "δ": "delta", "ε": "epsilon", "ζ": "zeta",
        "η": "eta", "θ": "theta", "ι": "iota", "κ": "kappa", "λ": "lambda", "μ": "mu",
        "ν": "nu", "ξ": "xi", "π": "pi", "ρ": "rho", "σ": "sigma", "ς": "sigma", "τ": "tau",
        "υ": "upsilon", "φ": "phi", "χ": "chi", "ψ": "psi", "ω": "omega",
        "Γ": "Gamma", "Δ": "Delta", "Θ": "Theta", "Λ": "Lambda", "Ξ": "Xi", "Π": "Pi",
        "Σ": "Sigma", "Φ": "Phi", "Ψ": "Psi", "Ω": "Omega",
    ]

    /// Names single Greek letters: "ρ=0.33" -> "rho=0.33", "θ1" -> "theta 1". Greek words are left
    /// alone, and so is μ before a letter, where it is a unit prefix (μm, μs).
    private static func nameGreekLetters(in text: String) -> String {
        let chars = Array(text)
        guard chars.contains(where: { greekNames[$0] != nil }) else { return text }
        var out = ""
        for (i, char) in chars.enumerated() {
            let previous = i > 0 ? chars[i - 1] : nil
            let next = i + 1 < chars.count ? chars[i + 1] : nil
            guard let name = greekNames[char],
                  !isGreek(previous), !isGreek(next),
                  !(char == "μ" && next?.isLetter == true) else {
                out.append(char)
                continue
            }
            if let previous, previous.isLetter || previous.isNumber { out.append(" ") }
            out += name
            if let next, next.isLetter || next.isNumber { out.append(" ") }
        }
        return out
    }

    private static func isGreek(_ char: Character?) -> Bool {
        guard let scalar = char?.unicodeScalars.first?.value else { return false }
        return (0x0370...0x03FF).contains(scalar) || (0x1F00...0x1FFF).contains(scalar)
    }
}

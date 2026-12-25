import Foundation

/// Normalizes scientific prose into natural, TTS-ready English using data-driven rules.
public enum TextNormalizer {

    private struct RegexReplacement: @unchecked Sendable {
        let regex: NSRegularExpression
        let apply: @Sendable (NSTextCheckingResult, NSString) -> String

        init(_ pattern: String, options: NSRegularExpression.Options = [],
             apply: @escaping @Sendable (NSTextCheckingResult, NSString) -> String) {
            self.regex = try! NSRegularExpression(pattern: pattern, options: options)
            self.apply = apply
        }

        init(_ pattern: String, options: NSRegularExpression.Options = [], template: String) {
            let regex = try! NSRegularExpression(pattern: pattern, options: options)
            self.regex = regex
            self.apply = { match, source in
                regex.replacementString(for: match, in: source as String, offset: 0, template: template)
            }
        }
    }

    // MARK: - Data-Driven Rule Tables

    /// Pronounceable ALLCAPS acronyms (2-5 letters) that should be spoken as words (lowercased)
    /// rather than spelled letter-by-letter.
    public static let pronounceableAcronyms: Set<String> = [
        "SAST", "NASA", "ORPO", "BERT", "BLEU", "ROUGE", "GLUE", "DARPA",
        "MNIST", "CIFAR", "CUDA", "JSON", "YAML", "SIMD", "RISC", "CISC",
        "BIOS", "CMOS", "DRAM", "SRAM", "VRAM", "ASCII", "UNIX", "LINUX",
        "POSIX", "GZIP", "ZLIB", "STEM", "MOOC", "AIDS", "SARS", "COVID",
        "GAN", "BASH", "PERL", "LISP", "RUST", "JAVA", "RUBY", "DART",
        "SWIFT", "BLAS", "NORM", "ADAM", "LORA", "QLORA", "ELMO", "WGAN",
        "DCGAN", "YOLO", "CLIP", "BLIP", "FLAN", "PALM", "BARD", "BART",
        "QWEN", "SWAG", "SVEN", "APPS", "RAG", "LIME", "SHAP", "SPEC", "NIST",
        // Common 3-5 letter English words that may appear in all-caps headings
        "THE", "AND", "FOR", "WITH", "FROM", "THAT", "THIS", "WORK",
        "PART", "DATA", "CASE", "NOTE", "TRUE", "FALSE", "NULL", "NONE",
        "STEP", "TASK", "CODE", "EVAL", "PASS"
    ]

    /// Roman numerals (2-5 letters) that should not be expanded into spaced letters.
    private static let romanNumerals: Set<String> = [
        "II", "III", "IV", "VI", "VII", "VIII", "IX", "XI", "XII"
    ]

    private static let abbreviationRules: [(pattern: String, replacement: String)] = [
        (#"(?i)\bw\.r\.t\.(?!\w)"#, "with respect to"),
        (#"(?i)\be\.g\.(?!\w)"#, "for example"),
        (#"(?i)\bi\.e\.(?!\w)"#, "that is"),
        (#"(?i)\bet\s+al\.(?!\w)"#, "and colleagues"),
        (#"(?i)\bvs\.(?!\w)"#, "versus"),
        (#"(?i)\bvs(?=[\s,;:\)])"#, "versus"),
        (#"(?i)\bresp\.(?!\w)"#, "respectively"),
        (#"(?i)\bapprox\.(?!\w)"#, "approximately"),
        (#"(?i)\betc\.(?!\w)"#, "et cetera"),
        (#"(?i)\bfigs\.(?!\w)"#, "Figures"),
        (#"(?i)\bfig\.(?!\w)"#, "Figure"),
        (#"(?i)\beqs\.(?!\w)"#, "Equations"),
        (#"(?i)\beq\.(?!\w)"#, "Equation"),
        (#"(?i)\bsecs\.(?!\w)"#, "Sections"),
        (#"(?i)\bsec\.(?!\w)"#, "Section"),
        (#"(?i)\btabs\.(?!\w)"#, "Tables"),
        (#"(?i)\btab\.(?!\w)"#, "Table"),
    ]

    private static let specialTermRules: [(pattern: String, template: String)] = [
        (#"(?<![A-Za-z0-9])C#(?![A-Za-z0-9])"#, "C sharp"),
        (#"(?<![A-Za-z0-9])IEEE(?![A-Za-z0-9])"#, "I triple E"),
        (#"(?<![A-Za-z0-9])C\+\+(?![A-Za-z0-9])"#, "C plus plus"),
        (#"(?i)(?<![A-Za-z0-9])(macro|micro|weighted)-F[1₁](?![A-Za-z0-9])"#, "$1 F 1"),
        (#"(?<![A-Za-z0-9])F[1₁](?![A-Za-z0-9])"#, "F 1"),
    ]

    private static let symbolRules: [(pattern: String, replacement: String)] = [
        ("↑", " up arrow "),
        ("↓", " down arrow "),
        ("≤", " less than or equal to "),
        ("≥", " greater than or equal to "),
        ("≠", " not equal to "),
        ("≈", " approximately "),
        ("→", " to "),
        ("←", " from "),
        ("↔", " if and only if "),
        ("⇒", " implies "),
        ("⇔", " if and only if "),
        ("∈", " in "),
        ("∉", " not in "),
        ("±", " plus or minus "),
        ("×", " times "),
        ("÷", " divided by "),
        ("∞", " infinity "),
        ("∀", " for all "),
        ("∃", " there exists "),
        ("∑", " sum "),
        ("∏", " product "),
        ("√", " square root of "),
        ("−", " minus "),
        ("->", " to "),
        ("<-", " from "),
        ("<=", " less than or equal to "),
        (">=", " greater than or equal to "),
        ("!=", " not equal to "),
        ("<", " less than "),
        (">", " greater than "),
    ]

    // MARK: - Compiled Pipeline

    private static let pipeline: [RegexReplacement] = {
        var rules: [RegexReplacement] = []

        // 1. URLs -> "link" (preserve trailing sentence punctuation)
        rules.append(RegexReplacement(#"(?:https?://|www\.)[^\s<>()\[\]\"']+"#) { match, source in
            let raw = source.substring(with: match.range)
            var trimmed = raw
            var trailing = ""
            while let last = trimmed.last, ".,;:!?".contains(last) {
                trailing.insert(last, at: trailing.startIndex)
                trimmed.removeLast()
            }
            return trimmed.isEmpty ? raw : "link" + trailing
        })

        // 1a. Emails -> "an email address"; "Pass@1" -> "pass at 1".
        rules.append(RegexReplacement(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, template: "an email address"))
        rules.append(RegexReplacement(#"(?<=[A-Za-z])@(?=\d|k\b)"#, template: " at "))
        // 1a2. "#Auto" -> "number of Auto", "#3" -> "number 3"; "&" -> "and".
        rules.append(RegexReplacement(#"(?<![A-Za-z0-9&])#\s?(?=[A-Za-z])"#, template: "number of "))
        rules.append(RegexReplacement(#"(?<![A-Za-z0-9&])#\s?(?=\d)"#, template: "number "))
        rules.append(RegexReplacement(#"\s*&\s*"#, template: " and "))
        // 1a3. Year-month dates are not ranges: "2021-03" -> "March 2021".
        rules.append(RegexReplacement(#"\b((?:19|20)\d{2})-(0[1-9]|1[0-2])\b(?!-\d)"#) { match, source in
            let year = source.substring(with: match.range(at: 1))
            let month = Int(source.substring(with: match.range(at: 2))) ?? 1
            return "\(DateFormatter().monthSymbols[month - 1]) \(year)"
        })

        // 1b. snake_case identifiers -> spaced words ("item_num" -> "item num")
        rules.append(RegexReplacement(#"(?<=[A-Za-z0-9])_+(?=[A-Za-z0-9])"#, template: " "))

        // 1b2. Slashes: "Qwen 2.5 / R2Vul" -> "Qwen 2.5, R2Vul"; "and/or" -> "and or".
        //       "C/C++" -> "C and C++"; other word/word pairs are alternatives: "CWE/CVE" -> "CWE or CVE".
        rules.append(RegexReplacement(#"\s+/\s+"#, template: ", "))
        rules.append(RegexReplacement(#"(?<![A-Za-z0-9])C/C\+\+"#, template: "C and C++"))
        rules.append(RegexReplacement(#"(?i)\band/or\b"#, template: "and or"))
        rules.append(RegexReplacement(#"(?<=[A-Za-z+#])/(?=[A-Za-z])"#, template: " or "))

        // 1c. Model names: "Qwen2.5-0.5B" -> "Qwen 2.5, 0.5B" (size suffix expanded by rule 5),
        //     "GPT4" -> "GPT 4". Runs before ranges so the hyphen is not read as "to".
        rules.append(RegexReplacement(#"\b([A-Za-z]{2,})(\d+(?:\.\d+)?)-(\d+(?:\.\d+)?[BMKbmk])\b"#, template: "$1 $2, $3"))
        rules.append(RegexReplacement(#"\b([A-Za-z]{2,})(\d+(?:\.\d+)?)(?=[\s,;:)/-]|$)"#, template: "$1 $2"))
        // 1c2. Hyphen between a name and a version: "GPT-4o" -> "GPT 4o", "Claude-4-Opus" -> "Claude 4 Opus",
        //      "4o" -> "4 o" so the o is not swallowed.
        rules.append(RegexReplacement(#"(?<=[A-Za-z])-(?=\d)"#, template: " "))
        rules.append(RegexReplacement(#"(?<=\b\d)-(?=[A-Z][a-z])"#, template: " "))
        rules.append(RegexReplacement(#"\b(\d+)o\b"#, template: "$1 o"))
        // 1d. Names with an inner digit: "R2Vul" -> "R 2 Vul", "Desc2Fix" -> "Desc 2 Fix".
        rules.append(RegexReplacement(#"\b([A-Za-z]+)(\d+)([A-Za-z]{2,})\b"#, template: "$1 $2 $3"))

        // 1e. Prefix hyphens the voice model stumbles on: "pre-training" -> "pre training",
        //     "re-ranking" -> "re ranking" (Kokoro read them as "portraying" and "ray ranking").
        rules.append(RegexReplacement(
            #"(?i)\b(pre|re|co|non|multi|self|anti|semi|sub|inter|intra|post|de|un|cross|meta|bi|tri|mis|over|under)-(?=[a-z])"#,
            template: "$1 "))
        // 1f. Capital run glued to a word: "VulLLM" -> "Vul LLM", "CodeBERT" -> "Code BERT", "macOS" -> "mac OS".
        rules.append(RegexReplacement(#"(?<=[a-z])(?=[A-Z]{2,}s?\b)"#, template: " "))

        // 2. Special tech/metric tokens
        for rule in specialTermRules {
            rules.append(RegexReplacement(rule.pattern, template: rule.template))
        }

        // 3. Abbreviations
        for rule in abbreviationRules {
            rules.append(RegexReplacement(rule.pattern, template: rule.replacement))
        }

        // Section sign before numbers: "§3.2" or "§ 3.2" -> "Section 3.2"
        rules.append(RegexReplacement(#"§\s*(?=\d)"#, template: "Section "))
        rules.append(RegexReplacement(#"§"#, template: ""))

        // Clean "Equation (3)" -> "Equation 3"
        rules.append(RegexReplacement(#"\b(Equation|Equations|Figure|Figures|Table|Tables|Section|Sections)\s+\((\d+(?:\.\d+)*)\)"#,
                                      template: "$1 $2"))

        // 4. Numeric ranges (before suffix expansion so "10k–20k" and "3–5%" both expand cleanly)
        rules.append(RegexReplacement(#"(?<![A-Za-z0-9.])(\d+(?:\.\d+)?[kKmMbB%]*)\s*[–—]\s*(\d+(?:\.\d+)?[kKmMbB%]*)(?![A-Za-z0-9.])"#,
                                      template: "$1 to $2"))
        rules.append(RegexReplacement(#"(?<![A-Za-z0-9.-])(\d+(?:\.\d+)?)\s*-\s*(\d+(?:\.\d+)?)(?![A-Za-z0-9.-])"#,
                                      template: "$1 to $2"))
        // Remaining em-dashes or spaced en-dashes between words -> comma pause
        rules.append(RegexReplacement(#"\s*—\s*"#, template: ", "))
        rules.append(RegexReplacement(#"\s+–\s+"#, template: ", "))

        // 5. Numbers with suffixes (%, k/K, M, B)
        rules.append(RegexReplacement(#"(\d+(?:\.\d+)?)\s*%"#) { match, source in
            let num = source.substring(with: match.range(at: 1))
            return "\(formatNumber(num)) percent"
        })
        rules.append(RegexReplacement(#"(?<![A-Za-z0-9.])(\d+(?:\.\d+)?)[kK](?![A-Za-z0-9])"#) { match, source in
            let num = source.substring(with: match.range(at: 1))
            return "\(formatNumber(num)) thousand"
        })
        rules.append(RegexReplacement(#"(?<![A-Za-z0-9.])(\d+(?:\.\d+)?)M(?![A-Za-z0-9])"#) { match, source in
            let num = source.substring(with: match.range(at: 1))
            return "\(formatNumber(num)) million"
        })
        rules.append(RegexReplacement(#"(?<![A-Za-z0-9.])(\d+(?:\.\d+)?)B(?![A-Za-z0-9])"#) { match, source in
            let num = source.substring(with: match.range(at: 1))
            return "\(formatNumber(num)) billion"
        })

        // 6. Approximate tilde before numbers
        rules.append(RegexReplacement(#"(?:(?<=\s)|^)[~∼]\s*(?=\d)"#, template: "approximately "))

        // 7. Unicode and comparison math symbols
        for rule in symbolRules {
            let escaped = NSRegularExpression.escapedPattern(for: rule.pattern)
            rules.append(RegexReplacement(escaped, template: rule.replacement))
        }

        // 8. ALLCAPS acronyms of 2-5 letters (with optional plural 's')
        rules.append(RegexReplacement(#"\b([A-Z]{2,5})(s)?\b"#) { match, source in
            let word = source.substring(with: match.range(at: 1))
            let pluralRange = match.range(at: 2)
            let suffix = pluralRange.location != NSNotFound ? source.substring(with: pluralRange) : ""

            if romanNumerals.contains(word) && suffix.isEmpty {
                return word
            }
            if pronounceableAcronyms.contains(word) {
                return word.lowercased() + suffix
            }
            let spelled = word.map(String.init).joined(separator: " ")
            return spelled + suffix
        })

        return rules
    }()

    private static let emptyParensRegex = try! NSRegularExpression(pattern: #"\(\s*\)"#)
    private static let doublePeriodRegex = try! NSRegularExpression(pattern: #"(?<!\.)\.\.(?!\.)"#)
        private static let collapseSpacesRegex = try! NSRegularExpression(pattern: #"[ \t\r\n]+"#)
    private static let spaceBeforePunctRegex = try! NSRegularExpression(pattern: #"\s+([.,;:!?])"#)

    // MARK: - Public API

    public static func normalize(_ text: String) -> String {
        guard !text.isEmpty else { return "" }

        // Normalize non-breaking spaces, zero-width chars, non-breaking hyphens, and footnote daggers
        var current = MathLetters.spoken(text)
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{2061}", with: "")
            .replacingOccurrences(of: "\u{2063}", with: "")
            .replacingOccurrences(of: "\u{2011}", with: "-")
            .replacingOccurrences(of: "†", with: "")
            .replacingOccurrences(of: "‡", with: "")

        for rule in pipeline {
            let ns = current as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            let matches = rule.regex.matches(in: current, range: fullRange)
            guard !matches.isEmpty else { continue }

            let result = NSMutableString(string: current)
            for match in matches.reversed() {
                let replacement = rule.apply(match, ns)
                result.replaceCharacters(in: match.range, with: replacement)
            }
            current = result as String
        }

        return cleanSpacing(current)
    }

    // MARK: - Helpers

    private static func formatNumber(_ raw: String) -> String {
        guard raw.contains(".") else { return raw }
        var s = raw
        while s.last == "0" {
            s.removeLast()
        }
        if s.last == "." {
            s.removeLast()
        }
        return s.isEmpty ? "0" : s
    }

    private static func cleanSpacing(_ input: String) -> String {
        var text = emptyParensRegex.stringByReplacingMatches(
            in: input, range: NSRange(location: 0, length: (input as NSString).length), withTemplate: "")
        text = doublePeriodRegex.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: ".")
        let ns1 = text as NSString
        var out = collapseSpacesRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: ns1.length),
            withTemplate: " "
        )
        let ns2 = out as NSString
        out = spaceBeforePunctRegex.stringByReplacingMatches(
            in: out,
            range: NSRange(location: 0, length: ns2.length),
            withTemplate: "$1"
        )
        out = out.replacingOccurrences(of: #"\(\s+"#, with: "(", options: .regularExpression)
            .replacingOccurrences(of: #"\s+\)"#, with: ")", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

import Foundation

/// Turns MinerU's raw formula output into normal LaTeX.
///
/// MinerU writes tokenised LaTeX (`\frac {a} {b}`, `x _ {t}`, `\mathbf {x}`) wrapped in `\[ \]`, and sometimes
/// emits unbalanced `\left`/`\right` or braces. This applies a port of the equation clean-up in
/// `mineru-vl-utils` (`post_process/equation_*.py`) plus the shared wrapper/`\tag` removal:
///
/// - wrappers (`\[ \]`, `$$`, `equation`) and `\tag{}` / `\label{}` are removed (`LatexSanitizer`),
/// - spaces that mean nothing in math mode are dropped, text-mode groups (`\text{...}`) keep theirs,
/// - `\big{)}` becomes `\big)`, `\coloneqq` becomes `:=`, `\eqqcolon` becomes `=:`,
/// - unmatched `\left` / `\right` lose their sizing command, and unmatched braces are removed.
///
/// Not ported: MinerU's double-subscript removal (it deletes the subscripts; the glyph gate rejects such output
/// instead) and its array-aware `\left`/`\right` repair (a plain stack match is used).
public enum MinerUFormulaCleanup {
    /// Cleaned LaTeX, or nil when the output is empty or says there is no equation.
    public static func clean(_ raw: String) -> String? {
        guard var s = LatexSanitizer.clean(raw) else { return nil }
        s = s.replacingOccurrences(of: #"\coloneqq"#, with: ":=")
        s = s.replacingOccurrences(of: #"\eqqcolon"#, with: "=:")
        s = normalizeSpacing(s)
        s = fixBigDelimiters(s)
        s = balanceLeftRight(s)
        s = removeUnbalancedBraces(s)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    // MARK: - Spacing

    /// Commands whose braced argument is set in text mode, so its spaces are real.
    private static let textModeCommands: Set<String> = [
        "text", "textrm", "textbf", "textit", "textsf", "texttt", "textnormal", "mbox", "hbox",
    ]

    /// Drops whitespace that TeX ignores in math mode. A single space stays after a control word that is followed
    /// by a letter (`\alpha x`), and inside `\text{...}` groups.
    static func normalizeSpacing(_ input: String) -> String {
        let chars = Array(input)
        var out = ""
        out.reserveCapacity(chars.count)
        var i = 0
        var pendingSpace = false
        var afterControlWord = false

        func isASCIILetter(_ c: Character) -> Bool { c.isASCII && c.isLetter }

        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace {
                pendingSpace = true
                i += 1
                continue
            }
            if pendingSpace {
                if afterControlWord, isASCIILetter(c) { out.append(" ") }
                pendingSpace = false
            }
            guard c == "\\" else {
                out.append(c)
                afterControlWord = false
                i += 1
                continue
            }
            // Control sequence.
            if i + 1 < chars.count, isASCIILetter(chars[i + 1]) {
                var j = i + 1
                while j < chars.count, isASCIILetter(chars[j]) { j += 1 }
                let name = String(chars[(i + 1)..<j])
                out.append("\\")
                out.append(name)
                i = j
                afterControlWord = true
                if textModeCommands.contains(name) {
                    var k = i
                    while k < chars.count, chars[k].isWhitespace { k += 1 }
                    if k < chars.count, chars[k] == "{", let end = matchingBrace(chars, from: k) {
                        out.append("{")
                        out.append(collapseWhitespace(chars[(k + 1)..<end]))
                        out.append("}")
                        i = end + 1
                        afterControlWord = false
                    }
                }
            } else if i + 1 < chars.count {
                // Control symbol: `\,` `\{` `\\` and the control space `\ `.
                out.append("\\")
                out.append(chars[i + 1])
                i += 2
                afterControlWord = false
            } else {
                out.append("\\")
                i += 1
                afterControlWord = false
            }
        }
        return out
    }

    /// Index of the `}` closing the `{` at `open`, skipping escaped braces; nil when unclosed.
    private static func matchingBrace(_ chars: [Character], from open: Int) -> Int? {
        var depth = 0
        var i = open
        while i < chars.count {
            switch chars[i] {
            case "\\": i += 1
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return i }
            default: break
            }
            i += 1
        }
        return nil
    }

    private static func collapseWhitespace(_ slice: ArraySlice<Character>) -> String {
        var out = ""
        var space = false
        for c in slice {
            if c.isWhitespace { space = true; continue }
            if space, !out.isEmpty { out.append(" ") }
            space = false
            out.append(c)
        }
        // A text group may end or start with a space that matters (`\text{if }`).
        if slice.last?.isWhitespace == true, !out.isEmpty { out.append(" ") }
        if slice.first?.isWhitespace == true, !out.isEmpty { out.insert(" ", at: out.startIndex) }
        return out
    }

    // MARK: - \big{)} and friends

    private static let bigDelimiter = try! NSRegularExpression(
        pattern: #"\\((?:[bB]ig{1,2})[lrm]?)\s*\{\s*(\\[{}|\\]|[()\[\]|./])\s*\}"#)

    /// `\big{)}` is not valid sizing; `\big)` is.
    static func fixBigDelimiters(_ s: String) -> String {
        let range = NSRange(s.startIndex..., in: s)
        return bigDelimiter.stringByReplacingMatches(in: s, range: range, withTemplate: #"\\$1$2"#)
    }

    // MARK: - \left / \right

    /// Removes the `\left` or `\right` that has no partner. `\left.` and `\right.` vanish; `\left(` leaves `(`.
    static func balanceLeftRight(_ s: String) -> String {
        let chars = Array(s)
        struct Token { var start: Int; var end: Int; var isLeft: Bool; var delimiter: Character? }
        var tokens: [Token] = []
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" {
                if i + 1 < chars.count, chars[i + 1].isASCII, chars[i + 1].isLetter {
                    var j = i + 1
                    while j < chars.count, chars[j].isASCII, chars[j].isLetter { j += 1 }
                    let name = String(chars[(i + 1)..<j])
                    if name == "left" || name == "right" {
                        var k = j
                        while k < chars.count, chars[k].isWhitespace { k += 1 }
                        // Delimiter: one character, or a control sequence (`\{`, `\langle`).
                        var end = k
                        if k < chars.count {
                            if chars[k] == "\\" {
                                end = k + 1
                                if end < chars.count, chars[end].isASCII, chars[end].isLetter {
                                    while end < chars.count, chars[end].isASCII, chars[end].isLetter { end += 1 }
                                } else if end < chars.count {
                                    end += 1
                                }
                            } else {
                                end = k + 1
                            }
                        }
                        tokens.append(Token(start: i, end: end, isLeft: name == "left",
                                            delimiter: k < chars.count && chars[k] == "." ? "." : nil))
                        i = max(end, j)
                        continue
                    }
                    i = j
                    continue
                }
                i += 2
                continue
            }
            i += 1
        }
        guard !tokens.isEmpty else { return s }

        var stack: [Int] = []
        var unmatched = Set<Int>()
        for (index, token) in tokens.enumerated() {
            if token.isLeft {
                stack.append(index)
            } else if stack.popLast() == nil {
                unmatched.insert(index)
            }
        }
        unmatched.formUnion(stack)
        guard !unmatched.isEmpty else { return s }

        var out = ""
        var cursor = 0
        for (index, token) in tokens.enumerated() where unmatched.contains(index) {
            out.append(contentsOf: chars[cursor..<token.start])
            let command = token.isLeft ? "\\left" : "\\right"
            let body = chars[(token.start + command.count)..<token.end]
            // Keep the delimiter, unless it is the invisible `.`.
            if token.delimiter != "." {
                out.append(contentsOf: body.drop(while: { $0.isWhitespace }))
            }
            cursor = token.end
        }
        out.append(contentsOf: chars[cursor...])
        return out
    }

    // MARK: - Braces

    /// Drops `{` and `}` that have no partner. Escaped braces (`\{`) do not count.
    static func removeUnbalancedBraces(_ s: String) -> String {
        let chars = Array(s)
        var stack: [Int] = []
        var unmatched = Set<Int>()
        for (i, c) in chars.enumerated() where c == "{" || c == "}" {
            var backslashes = 0
            var j = i - 1
            while j >= 0, chars[j] == "\\" { backslashes += 1; j -= 1 }
            if backslashes % 2 == 1 { continue }
            if c == "{" { stack.append(i) } else if stack.popLast() == nil { unmatched.insert(i) }
        }
        unmatched.formUnion(stack)
        guard !unmatched.isEmpty else { return s }
        return String(chars.enumerated().filter { !unmatched.contains($0.offset) }.map(\.element))
    }
}

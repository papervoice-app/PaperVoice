import Foundation

/// Cleans model output into bare display-math LaTeX: no code fences, `$$` / `\[ \]` / `equation` wrappers,
/// `\tag`, `\label` or `\nonumber`. Returns nil for "NONE" or an empty answer.
public enum LatexSanitizer {
    public static func clean(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            var lines = s.components(separatedBy: "\n")
            lines.removeFirst()
            if let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("```") { lines.removeLast() }
            s = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        s = s.replacingOccurrences(of: "`", with: "")
        let verdict = s.trimmingCharacters(in: CharacterSet(charactersIn: ".!\"' \n")).uppercased()
        if verdict == "NONE" || verdict.isEmpty { return nil }

        for (open, close) in [("$$", "$$"), ("\\[", "\\]"), ("\\(", "\\)"), ("$", "$")] {
            if s.hasPrefix(open), s.hasSuffix(close), s.count >= open.count + close.count {
                s = String(s.dropFirst(open.count).dropLast(close.count))
                s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        for env in ["equation*", "equation", "displaymath", "math"] {
            let open = "\\begin{\(env)}", close = "\\end{\(env)}"
            if s.hasPrefix(open), s.hasSuffix(close) {
                s = String(s.dropFirst(open.count).dropLast(close.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        s = s.replacingOccurrences(of: #"\\(?:tag\*?|label)\s*\{[^{}]*\}"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\\(?:nonumber|notag)\b"#, with: "", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
}

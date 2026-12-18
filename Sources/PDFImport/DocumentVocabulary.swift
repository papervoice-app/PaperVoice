import Foundation

/// The paper's own words, used to decide how to rejoin a word broken across two lines.
///
/// The spell checker knows "convergence" but not "backpropagation-through-time"; the paper itself
/// usually prints both words whole somewhere else. So before asking the spell checker, the
/// de-hyphenator looks here:
/// - `conver-` + `gence` is joined when "convergence" appears unhyphenated elsewhere;
/// - `state-of-the-` + `art` keeps its hyphen when "state-of-the-art" appears with its hyphen
///   inside a line.
/// Everything is case-folded. Line-break fragments (a line's last token ending in "-", and the first
/// token of the line after it) are never counted, because they say nothing about the real spelling.
struct DocumentVocabulary: Sendable {
    /// Whole words with no hyphen ("convergence"), plus the parts of hyphenated compounds.
    private(set) var wordCounts: [String: Int] = [:]
    /// Hyphenated compounds printed with their hyphen inside a line ("state-of-the-art").
    private(set) var compoundCounts: [String: Int] = [:]

    init() {}

    /// Builds the vocabulary from every extracted line's text, in reading order.
    init<S: Sequence>(lineTexts: S) where S.Element == String {
        var previousEndedWithHyphen = false
        for text in lineTexts {
            var tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !tokens.isEmpty else { continue }
            // The first word of the line after a break is the tail of a broken word, not a word.
            if previousEndedWithHyphen { tokens.removeFirst() }
            let endsWithBreakHyphen = Self.endsWithBreakHyphen(tokens.last)
            if endsWithBreakHyphen { tokens.removeLast() }
            for token in tokens { add(token) }
            previousEndedWithHyphen = endsWithBreakHyphen
        }
    }

    func wordCount(_ word: String) -> Int { wordCounts[Self.fold(word)] ?? 0 }
    func compoundCount(_ compound: String) -> Int { compoundCounts[Self.fold(compound)] ?? 0 }

    // MARK: - Tokenizing

    private static let hyphenLikeCharacters: Set<Character> = ["\u{2010}", "\u{2011}", "\u{2212}"]

    private static func fold(_ s: String) -> String {
        String(s.map { hyphenLikeCharacters.contains($0) ? "-" : $0 }).lowercased()
    }

    private static func endsWithBreakHyphen(_ token: String?) -> Bool {
        guard let token, token.count >= 2, let last = token.last else { return false }
        guard last == "-" || last == "\u{00AD}" || hyphenLikeCharacters.contains(last) else { return false }
        return token.dropLast().last?.isLetter == true
    }

    private mutating func add(_ rawToken: String) {
        let token = Self.fold(rawToken)
        let core = token.trimmingCharacters(in: Self.edgeCharacters)
        guard core.count >= 2 else { return }
        if core.range(of: #"^[a-z]+(?:-[a-z]+)+$"#, options: .regularExpression) != nil {
            compoundCounts[core, default: 0] += 1
            for part in core.split(separator: "-") where part.count >= 2 {
                wordCounts[String(part), default: 0] += 1
            }
        } else if core.range(of: #"^[a-z]+$"#, options: .regularExpression) != nil {
            wordCounts[core, default: 0] += 1
        }
    }

    /// Punctuation around a word: brackets, quotes, commas, trailing dots, stray hyphens.
    private static let edgeCharacters = CharacterSet.punctuationCharacters
        .union(.symbols)
}

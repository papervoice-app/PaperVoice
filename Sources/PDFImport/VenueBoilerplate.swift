import Foundation
import PaperModel

/// Publisher and venue boilerplate that rides along in the text layer of a PDF's first page (and as
/// footers): copyright notices, permission blocks, "ACM Reference Format", licensed-use stamps. None of
/// it belongs in the reading flow, so it is removed from body paragraphs (headings and titles are never
/// touched).
///
/// The rules are data: add a venue by adding one `Rule` to `rules`. They run on paragraph text before
/// paragraphs split by a column or page break are rejoined.
///
/// Being conservative: a paragraph longer than `defaultMaxWords` is never dropped, so a rule that
/// matches the start of a real paragraph cannot eat it. A rule that must drop a longer block says so
/// with its own `maxWords` (only the ACM permission block does).
enum VenueBoilerplate {
    enum Action: Sendable {
        /// Drop the whole paragraph when the pattern matches at least its start (or, for `.anywhere`, any part).
        case dropParagraph
        /// Cut the matched text out of the paragraph and keep the rest.
        case stripMatch
    }

    struct Rule: Sendable {
        var name: String
        var pattern: String
        var action: Action = .dropParagraph
        /// Longest paragraph (in words) this rule may drop.
        var maxWords: Int = VenueBoilerplate.defaultMaxWords
        /// Drop only when the paragraph just before it was also dropped as boilerplate (a bare DOI URL
        /// is body text unless it ends a copyright block).
        var requiresPrecedingDrop = false
        /// The paragraph after this one is the text it introduces ("ACM Reference Format:" + citation).
        var introducesFollower = false
    }

    static let defaultMaxWords = 120
    /// The ACM permission block is long (about 100 to 160 words with its ISBN and DOI lines).
    static let permissionMaxWords = 300

    static let rules: [Rule] = [
        // ACM: "Permission to make digital or hard copies of all or part of this work for personal or
        // classroom use is granted without fee provided that copies are not made or distributed for
        // profit ... Request permissions from permissions@acm.org." Runs through the DOI line.
        Rule(name: "acm-permission",
             pattern: #"^Permission to make digital or hard copies of (?:all or )?part of this work"#,
             maxWords: permissionMaxWords),

        // ACM: the "ACM Reference Format:" label. The citation text after it is the paragraph that
        // follows (or the same paragraph when the label shares its first line).
        Rule(name: "acm-reference-format",
             pattern: #"^ACM Reference Format:?"#,
             introducesFollower: true),

        // ACM: "© 2025 Copyright held by the owner/author(s). Publication rights licensed to ACM."
        Rule(name: "acm-copyright-owner",
             pattern: #"^©\s*(?:19|20)\d{2}\s+Copyright held by the owner/author\(s\)"#),

        // ACM: "ACM ISBN 979-8-4007-1234-5/25/06" and the bare "https://doi.org/10.1145/..." line that
        // close the block. Only with a boilerplate paragraph right before them.
        Rule(name: "acm-isbn",
             pattern: #"^ACM ISBN\s+[\dXx\-]+(?:/\d{2}/\d{2})?\.?(?:\s|$)"#,
             requiresPrecedingDrop: true),
        Rule(name: "acm-doi-line",
             pattern: #"^(?:https?://)?(?:dx\.)?doi\.org/10\.\d{4,9}/\S+$"#,
             requiresPrecedingDrop: true),

        // IEEE: "979-8-3503-1234-5/24/$31.00 ©2024 IEEE" (also the template's "XXX-X-XXXX-XXXX-X/XX/$31.00 ©20XX IEEE").
        Rule(name: "ieee-copyright-line",
             pattern: #"^[\dXx\-–]{8,}(?:/[\dXx]{2}){1,2}/\$\d+\.\d{2}\s*©\s*(?:20\d{2}|20XX)\s*IEEE\.?$"#,
             maxWords: 30),
        // IEEE: "© 2024 IEEE. Personal use of this material is permitted. Permission from IEEE must be obtained ..."
        Rule(name: "ieee-personal-use",
             pattern: #"^©\s*(?:19|20)\d{2}\s*IEEE\.?\s+Personal use of this material is permitted"#),

        // IEEE Xplore download stamp: "Authorized licensed use limited to: <university>. Downloaded on
        // <date> at <time> UTC from IEEE Xplore. Restrictions apply." Stripped from inside a longer
        // paragraph when it ran into body text; dropped when it stands alone.
        Rule(name: "ieee-licensed-use",
             pattern: #"Authorized licensed use limited to:[^\n]{0,250}?Restrictions apply\.?"#,
             action: .stripMatch),

        // arXiv side stamp that was not caught as rotated furniture: "arXiv:2504.04699v2 [cs.SE] 7 Aug 2025".
        Rule(name: "arxiv-stamp",
             pattern: #"^arXiv:\s*\d{4}\.\d{4,5}(?:v\d+)?\s*\[[A-Za-z.\-]+\]\s+\d{1,2}\s+[A-Z][a-z]{2,8}\.?\s+\d{4}$"#,
             maxWords: 15),

        // Springer: "© The Author(s), under exclusive license to Springer Nature Switzerland AG 2024"
        // and the shorter "© Springer Nature Switzerland AG 2024".
        Rule(name: "springer-exclusive-license",
             pattern: #"^©\s*(?:The Author\(s\)|Springer[^,.]*?)\s*,?\s*(?:\d{4}\s*)?under exclusive licen[cs]e to Springer"#),
        Rule(name: "springer-copyright-line",
             pattern: #"^©\s*Springer\b[^.]{0,80}?\b(?:19|20)\d{2}\.?$"#,
             maxWords: 15),
    ]

    private static let compiled: [(rule: Rule, regex: NSRegularExpression)] = rules.compactMap { rule in
        guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]) else { return nil }
        return (rule, regex)
    }

    /// Removes boilerplate from paragraph blocks. Headings, lists, references and every other kind of
    /// block pass through untouched.
    static func strip(blocks: [Block]) -> [Block] {
        var out: [Block] = []
        var previousDropped = false
        var dropFollower = false
        var followerPage = -1

        for block in blocks {
            guard case .paragraph(let inlines) = block.kind, block.role != .references else {
                out.append(block)
                previousDropped = false
                dropFollower = false
                continue
            }
            let text = inlines.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
            let words = text.split(whereSeparator: \.isWhitespace).count

            // The citation after a bare "ACM Reference Format:" label.
            if dropFollower, (block.pageIndex ?? -1) == followerPage, words <= defaultMaxWords, !text.isEmpty {
                dropFollower = false
                previousDropped = true
                continue
            }
            dropFollower = false

            if let (rule, remaining) = match(text: text, words: words, inlines: inlines, previousDropped: previousDropped) {
                switch remaining {
                case .dropped:
                    // A label alone on its paragraph ("ACM Reference Format:") introduces the next one.
                    if rule.introducesFollower, words <= 4 {
                        dropFollower = true
                        followerPage = block.pageIndex ?? -1
                    }
                    previousDropped = true
                    continue
                case .stripped(let newInlines):
                    var copy = block
                    copy.kind = .paragraph(newInlines)
                    out.append(copy)
                    previousDropped = false
                    continue
                }
            }
            out.append(block)
            previousDropped = false
        }
        return out
    }

    private enum Outcome {
        case dropped
        case stripped([Inline])
    }

    private static func match(text: String, words: Int, inlines: [Inline], previousDropped: Bool) -> (Rule, Outcome)? {
        let range = NSRange(text.startIndex..., in: text)
        for (rule, regex) in compiled {
            if rule.requiresPrecedingDrop && !previousDropped { continue }
            switch rule.action {
            case .dropParagraph:
                guard words <= rule.maxWords, regex.firstMatch(in: text, range: range) != nil else { continue }
                return (rule, .dropped)
            case .stripMatch:
                guard regex.firstMatch(in: text, range: range) != nil else { continue }
                // Standing alone (the match is nearly the whole paragraph): drop it.
                if words <= defaultMaxWords, let m = regex.firstMatch(in: text, range: range),
                   let r = Range(m.range, in: text), text.replacingCharacters(in: r, with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).isEmpty {
                    return (rule, .dropped)
                }
                // Otherwise cut it out of the text inlines that hold it whole.
                var changed = false
                let cleaned: [Inline] = inlines.map { inline in
                    guard case .text(let s, let style) = inline else { return inline }
                    let r = NSRange(s.startIndex..., in: s)
                    guard regex.firstMatch(in: s, range: r) != nil else { return inline }
                    changed = true
                    let replaced = regex.stringByReplacingMatches(in: s, range: r, withTemplate: "")
                    return .text(replaced.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression), style: style)
                }
                if changed { return (rule, .stripped(cleaned)) }
            }
        }
        return nil
    }
}

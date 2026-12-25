import CoreGraphics
import Foundation
import PaperModel
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - SpellChecker De-hyphenation Helper

enum Dehyphenator {
    static let compoundPrefixes: Set<String> = [
        "non", "pre", "post", "re", "sub", "multi", "cross", "well", "high", "low",
        "self", "anti", "semi", "co", "fine", "open", "large", "small", "state",
        "zero", "few", "end", "real", "full", "long", "short", "two", "one", "three",
        "chain", "security", "reasoning", "label", "domain", "task", "code", "model",
        "class", "function", "rule", "preference", "instruction", "prompt", "llm"
    ]

    /// Joins `previous` (ending in a line-break hyphen) with `next`. Deciding whether the hyphen goes away:
    /// 1. the paper's own vocabulary, when it has seen the word or compound whole elsewhere;
    /// 2. otherwise the system spell checker.
    static func join(previous: String, next: String, vocabulary: DocumentVocabulary? = nil) -> String {
        let trimmedPrev = previous.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        let trimmedNext = next.replacingOccurrences(of: #"^\s+"#, with: "", options: .regularExpression)

        guard trimmedPrev.hasSuffix("-") || trimmedPrev.hasSuffix("\u{00AD}"),
              let lastWord = lastAlphaToken(in: String(trimmedPrev.dropLast())),
              let firstWord = firstAlphaToken(in: trimmedNext) else {
            if trimmedPrev.isEmpty { return trimmedNext }
            if trimmedNext.isEmpty { return trimmedPrev }
            return trimmedPrev + " " + trimmedNext
        }

        // Soft hyphen is always a line-break hyphen
        if trimmedPrev.hasSuffix("\u{00AD}") {
            return String(trimmedPrev.dropLast()) + trimmedNext
        }

        let joined = lastWord + firstWord
        let lowerPrefix = lastWord.lowercased()
        let keepHyphen: Bool
        if let seen = vocabularyVerdict(previous: trimmedPrev, lastWord: lastWord, firstWord: firstWord, vocabulary: vocabulary) {
            keepHyphen = seen
        } else if compoundPrefixes.contains(lowerPrefix) && isValidWord(firstWord) && !isValidWord(joined) {
            keepHyphen = true
        } else if isValidWord(joined) {
            keepHyphen = false
        } else if isValidWord(lastWord) && isValidWord(firstWord) {
            keepHyphen = true
        } else {
            keepHyphen = false
        }

        if keepHyphen {
            return trimmedPrev + trimmedNext
        } else {
            return String(trimmedPrev.dropLast()) + trimmedNext
        }
    }

    /// True = keep the hyphen, false = drop it, nil = the paper never prints it whole (ask the spell checker).
    /// A compound ("state-of-the-" + "art") is judged by its whole token, not only the last word.
    private static func vocabularyVerdict(previous: String, lastWord: String, firstWord: String, vocabulary: DocumentVocabulary?) -> Bool? {
        guard let vocabulary else { return nil }
        let token = previous.range(of: #"\S+$"#, options: .regularExpression).map { String(previous[$0]) } ?? previous
        let stem = String(token.dropLast()).trimmingCharacters(in: .punctuationCharacters.union(.symbols).subtracting(CharacterSet(charactersIn: "-")))
        let whole = vocabulary.wordCount(lastWord + firstWord)
        let compound = vocabulary.compoundCount(stem + "-" + firstWord)
        if whole > compound { return false }
        if compound > whole { return true }
        return nil
    }

    private static func lastAlphaToken(in s: String) -> String? {
        guard let range = s.range(of: #"[A-Za-z]+$"#, options: .regularExpression) else { return nil }
        return String(s[range])
    }

    private static func firstAlphaToken(in s: String) -> String? {
        guard let range = s.range(of: #"^[A-Za-z]+"#, options: .regularExpression) else { return nil }
        return String(s[range])
    }

    private static func isValidWord(_ word: String) -> Bool {
        guard word.count >= 2 else { return false }
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        let range = NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
        return range.location == NSNotFound
        #elseif canImport(UIKit)
        let checker = UITextChecker()
        let range = checker.rangeOfMisspelledWord(in: word, range: NSRange(location: 0, length: word.utf16.count), startingAt: 0, wrap: false, language: "en")
        return range.location == NSNotFound
        #else
        return false
        #endif
    }
}

// MARK: - Inline Builder (math, citations, cross-refs, footnoteRefs, styles)

enum InlineBuilder {
    private static let bracketCiteRegex = try! NSRegularExpression(pattern: #"\[\d+(?:\s*[-–,]\s*\d+)*\]"#)
    private static let parenCiteRegex = try! NSRegularExpression(
        pattern: #"\((?:[A-Z][A-Za-z\-']+(?:(?:\s+and\s+|\s*,\s*(?:and\s+)?)[A-Z][A-Za-z\-']+)*(?:\s+et\s+al\.?)?,?\s*(?:19|20)\d{2}[a-z]?(?:\s*;\s*[A-Z][A-Za-z\-']+(?:(?:\s+and\s+|\s*,\s*(?:and\s+)?)[A-Z][A-Za-z\-']+)*(?:\s+et\s+al\.?)?,?\s*(?:19|20)\d{2}[a-z]?)*)\)"#
    )
    private static let narrativeCiteRegex = try! NSRegularExpression(
        pattern: #"\b[A-Z][A-Za-z\-']+(?:\s+(?:and|&)\s+[A-Z][A-Za-z\-']+|\s+et\s+al\.?)\s*\((?:19|20)\d{2}[a-z]?\)"#
    )
    /// Web addresses, DOIs and arXiv IDs printed in the text. PDFs carry them as plain text, so they
    /// become `.link` inlines here to be tappable in the reader.
    private static let linkRegex = try! NSRegularExpression(
        pattern: #"(?:https?://|www\.)[^\s<>()\[\]"']+|\b(?:dx\.)?doi\.org/10\.\d{4,9}/[^\s<>"']+|\bdoi:\s?10\.\d{4,9}/[^\s<>"']+|\barXiv:\s?\d{4}\.\d{4,5}(?:v\d+)?"#,
        options: [.caseInsensitive]
    )

    /// The address a matched link opens, or nil when the match is not a usable link.
    static func linkURL(for matched: String) -> String? {
        let lower = matched.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return matched }
        if lower.hasPrefix("www.") || lower.hasPrefix("doi.org/") || lower.hasPrefix("dx.doi.org/") { return "https://" + matched }
        if lower.hasPrefix("doi:") {
            return "https://doi.org/" + matched.dropFirst(4).trimmingCharacters(in: .whitespaces)
        }
        if lower.hasPrefix("arxiv:") {
            return "https://arxiv.org/abs/" + matched.dropFirst(6).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static let crossRefRegex = try! NSRegularExpression(
        pattern: #"\b(?:Figure|Fig\.|Table|Eq\.|Equation|Section|Sec\.|Appendix|Listing|Algorithm)\s+(?:\(?\d+(?:\.\d+)*\)?|[A-Z](?:\.\d+)*)\b"#
    )

    static func buildInlines(from lines: [ExtractedLine], footnoteMarks: [String: String], vocabulary: DocumentVocabulary? = nil) -> [Inline] {
        guard !lines.isEmpty else { return [] }
        var rawInlines: [Inline] = []

        for (lineIdx, line) in lines.enumerated() {
            if lineIdx > 0 {
                // Join line break with de-hyphenation on the trailing text inline
                let nextText = line.text
                if case .text(let prevStr, let prevStyle)? = rawInlines.last {
                    let prevTrimmed = prevStr.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
                    if prevTrimmed.hasSuffix("-") || prevTrimmed.hasSuffix("\u{00AD}") {
                        let firstWord = nextText.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
                        // Replace prev trailing token + hyphen, and strip firstWord from current line's spans.
                        // The whole token (not just its last word) goes to the de-hyphenator so that
                        // "state-of-the-" + "art" can be judged as the compound it is.
                        if let lastWordRange = prevTrimmed.range(of: #"\S*[A-Za-z][-\u{00AD}]$"#, options: .regularExpression) {
                            let prefix = String(prevTrimmed[..<lastWordRange.lowerBound])
                            let mergedWord = Dehyphenator.join(previous: String(prevTrimmed[lastWordRange]), next: firstWord, vocabulary: vocabulary)
                            rawInlines[rawInlines.count - 1] = .text(prefix + mergedWord, style: prevStyle)
                            var remainingLine = line
                            stripPrefixChars(firstWord.count, from: &remainingLine)
                            rawInlines.append(contentsOf: convertLineSpans(remainingLine, footnoteMarks: footnoteMarks))
                            continue
                        }
                    }
                }
                if case .text(let s, let st)? = rawInlines.last, !s.hasSuffix(" ") {
                    rawInlines[rawInlines.count - 1] = .text(s + " ", style: st)
                } else {
                    rawInlines.append(.text(" "))
                }
            }
            rawInlines.append(contentsOf: convertLineSpans(line, footnoteMarks: footnoteMarks))
        }

        let coalesced = coalesceTextInlines(rawInlines)
        return parseCitationsAndCrossRefs(coalesced)
    }

    static func buildInlines(fromPlainText text: String) -> [Inline] {
        parseCitationsAndCrossRefs([.text(text)])
    }

    private static func stripPrefixChars(_ count: Int, from line: inout ExtractedLine) {
        var remaining = count
        var newSpans: [ExtractedSpan] = []
        var skippingLeadingSpaces = true
        for var span in line.spans {
            if skippingLeadingSpaces {
                let trimmed = span.text.drop(while: { $0 == " " })
                if trimmed.isEmpty { continue }
                span.text = String(trimmed)
                skippingLeadingSpaces = false
            }
            if remaining > 0 {
                if span.text.count <= remaining {
                    remaining -= span.text.count
                    continue
                } else {
                    span.text = String(span.text.dropFirst(remaining))
                    remaining = 0
                }
            }
            newSpans.append(span)
        }
        line.spans = newSpans
    }

    private static func convertLineSpans(_ line: ExtractedLine, footnoteMarks: [String: String]) -> [Inline] {
        var out: [Inline] = []
        var mathBuffer = ""
        var mathPieces: [InlineMathLatex.Piece] = []
        var inMathRun = false

        func appendMath(_ span: ExtractedSpan) {
            mathBuffer += span.text
            mathPieces.append(.init(text: span.text, level: mathLevel(of: span)))
        }

        func flushMath() {
            if !mathBuffer.isEmpty {
                for segment in InlineMathLatex.segments(of: mathPieces) {
                    switch segment {
                    case .text(let text):
                        out.append(.text(text))
                    case .formula(let pieces):
                        // Spaces go outside the formula, so it does not stick to the next word.
                        let text = pieces.map(\.text).joined()
                        let trimmed = text.trimmingCharacters(in: .whitespaces)
                        if text.first?.isWhitespace == true { out.append(.text(" ")) }
                        guard !trimmed.isEmpty else { continue }
                        out.append(.math(latex: InlineMathLatex.latex(from: pieces), fallbackText: trimmed))
                        if text.last?.isWhitespace == true { out.append(.text(" ")) }
                    }
                }
                mathBuffer = ""
            }
            mathPieces = []
            inMathRun = false
        }

        for (idx, span) in line.spans.enumerated() {
            let trimmed = span.text.trimmingCharacters(in: .whitespaces)

            // Footnote reference check (superscript matching a footnote mark on this page)
            if span.isSuperscript, let fnID = footnoteMarks[trimmed] {
                flushMath()
                out.append(.footnoteRef(footnoteID: fnID, mark: trimmed))
                continue
            }

            // A variable set in the text font ("we count N" + lowered "steps") starts a formula too.
            if !inMathRun, isVariableScript(span), case .text(let before, let style)? = out.last,
               let variable = trailingVariable(in: before, script: span) {
                out[out.count - 1] = .text(String(before.dropLast(variable.count)), style: style)
                mathBuffer = variable
                mathPieces = [.init(text: variable, level: .base)]
                inMathRun = true
            }

            // Inline math detection
            let isMathSymbolRun = containsInlineMathSymbol(span.text)
            let isMathVariableSub = (span.isSubscript || span.isSuperscript || [.sub, .sup].contains(span.mathLevel)) && inMathRun
            let isSingleItalicVarWithSub: Bool = {
                guard span.isItalic && trimmed.count == 1 && trimmed.first?.isLetter == true else { return false }
                let nextIsSubOrSup = idx + 1 < line.spans.count && (line.spans[idx + 1].isSubscript || line.spans[idx + 1].isSuperscript)
                return nextIsSubOrSup
            }()

            if span.isMathFont || isMathSymbolRun || isMathVariableSub || isSingleItalicVarWithSub {
                inMathRun = true
                appendMath(span)
                continue
            }

            // Bridge short math connectors inside an active math run
            if inMathRun && trimmed.count <= 2 && trimmed.allSatisfy({ "=<>+-−,()[]|".contains($0) }) {
                appendMath(span)
                continue
            }

            flushMath()
            var style: InlineStyle = []
            if span.isBold { style.insert(.bold) }
            if span.isItalic { style.insert(.italic) }
            if span.isMonospace { style.insert(.monospace) }
            if span.isSuperscript { style.insert(.superscript) }
            if span.isSubscript { style.insert(.subscript_) }
            out.append(.text(span.text, style: style))
        }
        flushMath()
        return out
    }

    private static func mathLevel(of span: ExtractedSpan) -> MathLevel {
        span.mathLevel ?? (span.isSubscript ? .sub : span.isSuperscript ? .sup : .base)
    }

    /// Subscripts, and the few superscripts that are not footnote or reference numbers.
    private static func isVariableScript(_ span: ExtractedSpan) -> Bool {
        let text = span.text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.count <= 12, span.text.first?.isWhitespace == false else { return false }
        switch mathLevel(of: span) {
        case .sub: return text.allSatisfy { $0.isLetter || $0.isNumber || ",+-−".contains($0) }
        case .sup: return ["2", "3", "+", "-", "−"].contains(text)
        case .base, .unknown: return false
        }
    }

    /// The variable a text run ends with: "actions, A" -> "A". A whole word counts only with a
    /// lowered letter ("Similarity" + "A"), so CO₂ and footnote numbers stay text.
    private static func trailingVariable(in text: String, script: ExtractedSpan) -> String? {
        let word = String(text.reversed().prefix { $0.isLetter }.reversed())
        guard !word.isEmpty else { return nil }
        if let previous = text.dropLast(word.count).last, !previous.isWhitespace, !"([{,=/".contains(previous) { return nil }
        if word.count == 1 { return word }
        let lowered = script.text.trimmingCharacters(in: .whitespaces)
        return mathLevel(of: script) == .sub && lowered.allSatisfy(\.isLetter) ? word : nil
    }

    private static func containsInlineMathSymbol(_ text: String) -> Bool {
        let mathChars: Set<Character> = [
            "∑", "∏", "∫", "∈", "∉", "∀", "∃", "≈", "≤", "≥", "≠", "→", "←",
            "↔", "↦", "≻", "≺", "σ", "λ", "θ", "α", "β", "γ", "δ", "ε", "μ",
            "π", "φ", "ψ", "ω", "∇", "∂", "∞", "√", "±", "×", "÷"
        ]
        return text.contains { mathChars.contains($0) }
    }

    private static func coalesceTextInlines(_ inlines: [Inline]) -> [Inline] {
        var result: [Inline] = []
        for item in inlines {
            if case .text(let s, let st) = item {
                if s.isEmpty { continue }
                if case .text(let prevS, let prevSt)? = result.last, prevSt == st {
                    result[result.count - 1] = .text(prevS + s, style: st)
                } else {
                    result.append(item)
                }
            } else {
                result.append(item)
            }
        }
        return result
    }

    private static func parseCitationsAndCrossRefs(_ inlines: [Inline]) -> [Inline] {
        var result: [Inline] = []
        for item in inlines {
            guard case .text(let str, let style) = item, !style.contains(.monospace) else {
                result.append(item)
                continue
            }
            result.append(contentsOf: splitTextCitationsAndRefs(str, style: style))
        }
        return result
    }

    private static func splitTextCitationsAndRefs(_ str: String, style: InlineStyle) -> [Inline] {
        let ns = str as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        enum MatchKind {
            case citation(keys: [String])
            case crossRef
            case link(url: String)
        }
        struct Hit {
            var range: NSRange
            var kind: MatchKind
        }

        var hits: [Hit] = []
        for m in bracketCiteRegex.matches(in: str, range: fullRange) {
            let raw = ns.substring(with: m.range)
            let keys = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            hits.append(Hit(range: m.range, kind: .citation(keys: keys)))
        }
        for m in parenCiteRegex.matches(in: str, range: fullRange) {
            let raw = ns.substring(with: m.range)
            let keys = raw.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
                .split(separator: ";")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            hits.append(Hit(range: m.range, kind: .citation(keys: keys)))
        }
        for m in narrativeCiteRegex.matches(in: str, range: fullRange) {
            let raw = ns.substring(with: m.range)
            hits.append(Hit(range: m.range, kind: .citation(keys: [raw])))
        }
        for m in crossRefRegex.matches(in: str, range: fullRange) {
            hits.append(Hit(range: m.range, kind: .crossRef))
        }
        for m in linkRegex.matches(in: str, range: fullRange) {
            // Sentence punctuation after an address belongs to the sentence.
            var range = m.range
            while range.length > 0,
                  let last = ns.substring(with: NSRange(location: NSMaxRange(range) - 1, length: 1)).unicodeScalars.first,
                  ".,;:!?".unicodeScalars.contains(last) {
                range.length -= 1
            }
            let matched = ns.substring(with: range)
            if let url = linkURL(for: matched) {
                hits.append(Hit(range: range, kind: .link(url: url)))
            }
        }

        guard !hits.isEmpty else { return [.text(str, style: style)] }
        hits.sort {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            return $0.range.length > $1.range.length
        }

        var out: [Inline] = []
        var cursor = 0
        for hit in hits {
            guard hit.range.location >= cursor else { continue }
            if hit.range.location > cursor {
                let prefix = ns.substring(with: NSRange(location: cursor, length: hit.range.location - cursor))
                if !prefix.isEmpty { out.append(.text(prefix, style: style)) }
            }
            let matched = ns.substring(with: hit.range)
            switch hit.kind {
            case .citation(let keys):
                out.append(.citation(display: matched, keys: keys))
            case .crossRef:
                out.append(.crossRef(display: matched, targetBlockID: nil))
            case .link(let url):
                out.append(.link(text: matched, url: url))
            }
            cursor = hit.range.location + hit.range.length
        }
        if cursor < ns.length {
            let tail = ns.substring(from: cursor)
            if !tail.isEmpty { out.append(.text(tail, style: style)) }
        }
        return out
    }
}

// MARK: - Block Builder

struct PageProcessedElements: Sendable {
    var pageIndex: Int
    var pageBounds: CGRect
    var layout: ColumnLayout
    var orderedElements: [PageElement]
    var footnoteMarks: [String: String]
}

enum BlockBuilder {
    static func buildPaper(
        pages: [PageProcessedElements],
        footnotes: [Footnote],
        bodyFontSize: CGFloat,
        arxivID: String?,
        pdfMetadataTitle: String? = nil,
        fallbackTitle: String
    ) -> Paper {
        var title = fallbackTitle
        var authors: [String] = []
        var blocks: [Block] = []
        var currentRole: BlockRole = .front
        var nextBlockIndex = 0

        // The paper's own words, built once, so broken words are rejoined as the paper spells them.
        let vocabulary = DocumentVocabulary(lineTexts: pages.flatMap { page in
            page.orderedElements.compactMap { element -> String? in
                if case .line(let l) = element.kind { return l.text }
                return nil
            }
        })

        func appendBlock(_ kind: BlockKind, role: BlockRole? = nil, pageIndex: Int) {
            let id = "b\(nextBlockIndex)"
            nextBlockIndex += 1
            blocks.append(Block(id: id, kind: kind, role: role ?? currentRole, pageIndex: pageIndex))
        }

        // 1. Extract Title & Authors from page 0 top elements
        var consumedPage0FrontLineIDs = Set<Int>()
        if let p0 = pages.first {
            let frontResult = extractFrontMatter(from: p0, bodyFontSize: bodyFontSize)
            if let t = frontResult.title, !t.isEmpty {
                title = resolveTitleCasing(extracted: t, metadataTitle: pdfMetadataTitle)
            }
            authors = frontResult.authors
            consumedPage0FrontLineIDs = frontResult.consumedLineIDs
            for blockKind in frontResult.frontBlocks {
                if case .heading(let lvl, let num, _) = blockKind, lvl == 1, num == nil {
                    appendBlock(.heading(level: lvl, number: num, text: title), role: .front, pageIndex: 0)
                } else {
                    appendBlock(blockKind, role: .front, pageIndex: 0)
                }
            }
        }

        // 2. Walk pages and elements in reading order
        var lastHeading: LastHeading?
        for page in pages {
            let colMetrics = computeColumnMetrics(elements: page.orderedElements, layout: page.layout, pageWidth: page.pageBounds.width)
            let headingBodySize = localBodyFontSize(page: page, documentBodySize: bodyFontSize)
            var pendingLines: [ExtractedLine] = []

            func flushPendingLines() {
                guard !pendingLines.isEmpty else { return }
                if currentRole == .references {
                    let refBlocks = buildReferenceBlocks(lines: pendingLines, colMetrics: colMetrics, footnoteMarks: page.footnoteMarks, vocabulary: vocabulary)
                    for ref in refBlocks {
                        appendBlock(ref, role: .references, pageIndex: page.pageIndex)
                    }
                } else {
                    let prevWasOrderedList: Bool = {
                        if let last = blocks.last, last.role == currentRole, case .list(true, _) = last.kind {
                            return true
                        }
                        return false
                    }()
                    let built = buildProseBlocks(
                        lines: pendingLines,
                        colMetrics: colMetrics,
                        bodyFontSize: bodyFontSize,
                        footnoteMarks: page.footnoteMarks,
                        currentRole: currentRole,
                        allowSingleOrderedContinuation: prevWasOrderedList,
                        vocabulary: vocabulary
                    )
                    for b in built {
                        appendBlock(b, role: currentRole, pageIndex: page.pageIndex)
                    }
                }
                pendingLines.removeAll()
            }

            for element in page.orderedElements {
                switch element.kind {
                case .equation(let eq):
                    flushPendingLines()
                    appendBlock(.equation(Equation(latex: nil, number: eq.number, imagePath: eq.imagePath, rawText: eq.rawText)), pageIndex: page.pageIndex)

                case .table(let tbl):
                    flushPendingLines()
                    let capInlines = tbl.captionText.isEmpty ? [] : InlineBuilder.buildInlines(fromPlainText: tbl.captionText)
                    let notesInlines = tbl.noteTexts.map { InlineBuilder.buildInlines(fromPlainText: $0) }
                    appendBlock(.table(Table(
                        label: tbl.label,
                        caption: capInlines,
                        rows: tbl.rows,
                        headerRowCount: tbl.headerRowCount,
                        notes: notesInlines,
                        imagePath: tbl.imagePath
                    )), pageIndex: page.pageIndex)

                case .figure(let fig):
                    flushPendingLines()
                    let capInlines = fig.captionText.isEmpty ? [] : InlineBuilder.buildInlines(fromPlainText: fig.captionText)
                    appendBlock(.figure(Figure(
                        label: fig.label,
                        caption: capInlines,
                        imagePaths: fig.imagePaths
                    )), pageIndex: page.pageIndex)

                case .line(let line):
                    if page.pageIndex == 0 && consumedPage0FrontLineIDs.contains(line.id) {
                        continue
                    }

                    // A heading wrapped over several lines ("The Smell" / "of Kerosene:") is one heading.
                    if pendingLines.isEmpty, let lh = lastHeading, blocks.last?.id == lh.blockID,
                       canContinueHeading(lh, with: line),
                       case .heading(let lvl, let num, let text)? = blocks.last?.kind {
                        let merged = text + " " + line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        blocks[blocks.count - 1].kind = .heading(level: lvl, number: num, text: merged)
                        lastHeading = LastHeading(blockID: lh.blockID, line: line, text: merged)
                        continue
                    }

                    // Check for bold/small-caps run-in paragraph heading ("Preference Dataset. Existing VD...")
                    if let runIn = parseRunInHeading(line: line, bodyFontSize: bodyFontSize, currentRole: currentRole) {
                        flushPendingLines()
                        if page.pageIndex == 0 && currentRole == .front {
                            currentRole = .abstract
                        }
                        currentRole = nextRole(forHeading: runIn.headingText, number: nil, currentRole: currentRole)
                        appendBlock(.heading(level: 3, number: nil, text: runIn.headingText), role: currentRole, pageIndex: page.pageIndex)
                        pendingLines.append(runIn.remainderLine)
                        continue
                    }

                    // Flush if paragraph break from previous line in pendingLines
                    let isParaStart = pendingLines.isEmpty || shouldBreakParagraph(
                        prev: pendingLines.last!,
                        next: line,
                        colMetrics: colMetrics,
                        bodyFontSize: bodyFontSize,
                        role: currentRole,
                        inList: pendingLines.first.map { isBulletOrOrderedStart($0.text.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? false,
                        prevPrev: pendingLines.count >= 2 ? pendingLines[pendingLines.count - 2] : nil
                    )
                    if isParaStart {
                        flushPendingLines()
                    }

                    // Check if this line is a standalone heading (and whether it transitions BlockRole)
                    if let split = splitNumberedRunInHeading(line: line, bodyFontSize: headingBodySize) {
                        flushPendingLines()
                        currentRole = nextRole(forHeading: split.heading.text, number: split.heading.number, currentRole: currentRole)
                        appendBlock(.heading(level: split.heading.level, number: split.heading.number, text: split.heading.text), role: currentRole, pageIndex: page.pageIndex)
                        pendingLines.append(split.remainder)
                        continue
                    }
                    if let heading = parseHeading(line: line, bodyFontSize: headingBodySize, currentRole: currentRole) {
                        flushPendingLines()
                        currentRole = nextRole(forHeading: heading.text, number: heading.number, currentRole: currentRole)
                        appendBlock(.heading(level: heading.level, number: heading.number, text: heading.text), role: currentRole, pageIndex: page.pageIndex)
                        lastHeading = LastHeading(blockID: blocks[blocks.count - 1].id, line: line, text: heading.text)
                        continue
                    }

                    // Transition from .front to .abstract if first body paragraph on page 0 has no explicit "Abstract" heading
                    if page.pageIndex == 0 && currentRole == .front {
                        let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if t.hasPrefix("Abstract") || t.count > 45 {
                            currentRole = .abstract
                        }
                    }

                    pendingLines.append(line)
                }
            }

            flushPendingLines()
        }

        // 3. Coalesce adjacent list blocks of the same kind, and resolve crossRef targetBlockIDs
        // Copyright and permission boilerplate goes before split paragraphs are rejoined, so a notice
        // cut off at a column break cannot be glued to the text that follows.
        blocks = VenueBoilerplate.strip(blocks: blocks)
        blocks = mergeContinuationParagraphs(blocks: blocks, vocabulary: vocabulary)
        blocks = coalesceAdjacentLists(blocks: blocks)
        blocks = resolveCrossReferences(blocks: blocks)
        blocks = restoreSmallCapsNames(blocks: blocks, title: title)
        blocks = repairEarlyBackMatter(blocks: blocks)
        blocks = dropRepeatedTitleHeadings(blocks: blocks, title: title)

        return Paper(
            title: title,
            authors: authors,
            arxivID: arxivID,
            source: .pdfOnDevice,
            blocks: blocks,
            footnotes: footnotes
        )
    }


    // MARK: - Heading plausibility and wrapped headings

    struct LastHeading {
        var blockID: String
        var line: ExtractedLine
        var text: String
    }

    /// Text-only checks shared by every heading rule: rejects OCR/figure debris ("I I", "_ /Pey/Cp"),
    /// definitions, epigraphs and quotes that start in lower case ("odyssey - n., a long journey ..."),
    /// and long comma-laden sentences that merely happen to be set in a large font.
    static func isPlausibleHeadingText(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip a leading section number so "3.2 foo" is judged on its words.
        var body = t
        if let r = body.range(of: #"^(?:\d+(?:\.\d+)*\.?|[A-Z]\.\d+|[IVX]+\.)\s+"#, options: .regularExpression) {
            body.removeSubrange(r)
        }
        guard let first = body.unicodeScalars.first,
              CharacterSet.uppercaseLetters.union(.decimalDigits).union(CharacterSet(charactersIn: "\"'“‘(["))
                .contains(first) else {
            return false
        }
        // Math and OCR debris: equations, "(2.7-11)" equation references, strings of 1-2 character tokens.
        if body.contains("=") || body.contains("±") || body.contains("·") { return false }
        if body.range(of: #"\(\d+(?:\.\d+)*[-–]\d+\)"#, options: .regularExpression) != nil { return false }
        let letters = body.filter(\.isLetter).count
        if letters < 3 { return false }
        let visible = body.filter { !$0.isWhitespace }.count
        if Double(letters) / Double(max(visible, 1)) < 0.6 { return false }
        let words = body.split(separator: " ")
        if !words.contains(where: { $0.filter(\.isLetter).count >= 3 }) { return false }
        if words.count >= 3 && words.filter({ $0.count <= 2 }).count * 2 > words.count { return false }
        if words.count >= 8 && (body.contains(", ") || body.contains("; ")) { return false }
        if body.hasSuffix(",") || body.hasSuffix(";") { return false }
        return true
    }

    /// "1.3.2 The Equation of Relative Motion. Before we may apply ..." is a numbered run-in heading:
    /// the title ends at the first period, the rest of the line starts the paragraph.
    static func splitNumberedRunInHeading(line: ExtractedLine, bodyFontSize: CGFloat) -> (heading: HeadingMatch, remainder: ExtractedLine)? {
        let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.spans.count >= 1,
              let m = matchRegex(#"^(\d+(?:\.\d+)+)\s+([A-Z][^.]{2,80}?)\.\s+(\S.*)$"#, in: t) else { return nil }
        let title = m[2]
        guard m[1].split(separator: ".").count >= 3 || line.isBold else { return nil }
        guard title.split(separator: " ").count <= 12, isPlausibleHeadingText(title) else { return nil }
        let level = min(3, max(2, m[1].split(separator: ".").count))
        var rest = line
        rest.text = m[3]
        var span = line.spans.last!
        span.text = m[3]
        rest.spans = [span]
        rest.isBold = false
        return (HeadingMatch(level: level, number: m[1], text: title), rest)
    }

    /// Whether `line` is the next physical line of the heading `lh` (same page, size, weight, tight leading).
    static func canContinueHeading(_ lh: LastHeading, with line: ExtractedLine) -> Bool {
        let prev = lh.line
        guard line.pageIndex == prev.pageIndex, !line.isRotated, !line.insideGraphic else { return false }
        guard abs(line.fontSize - prev.fontSize) <= 0.6, line.isBold == prev.isBold else { return false }
        let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 100, !isBulletOrOrderedStart(t) else { return false }
        if t.range(of: #"^\d+(?:\.\d+)*\.?\s"#, options: .regularExpression) != nil { return false }
        if let last = lh.text.last, ".!?".contains(last) { return false }
        let gap = max(prev.bounds.minY - line.bounds.maxY, line.bounds.minY - prev.bounds.maxY)
        guard gap < prev.fontSize * 0.9 else { return false }
        // Same column: the horizontal extents must overlap.
        guard line.bounds.maxX > prev.bounds.minX, line.bounds.minX < prev.bounds.maxX else { return false }
        // A bold run-in paragraph opener ("Vulnerability Data Collection. Tasks in ...") is not a continuation.
        let spansUniform = line.spans.allSatisfy {
            $0.isBold == prev.isBold || $0.text.trimmingCharacters(in: .whitespaces).isEmpty
        }
        guard spansUniform, t.split(separator: " ").count <= 10 else { return false }
        return lh.text.split(separator: " ").count + t.split(separator: " ").count <= 20
    }

    /// Dominant font size on one page (by characters), used when it is clearly larger than the document's
    /// body size: scanned books carry per-page OCR sizes, and a whole page of 12pt body text is not a
    /// page of headings.
    static func localBodyFontSize(page: PageProcessedElements, documentBodySize: CGFloat) -> CGFloat {
        var counts: [CGFloat: Int] = [:]
        var lines = 0
        for el in page.orderedElements {
            guard case .line(let l) = el.kind else { continue }
            let len = l.text.trimmingCharacters(in: .whitespaces).count
            guard len >= 15 else { continue }
            lines += 1
            counts[(l.fontSize * 2).rounded() / 2, default: 0] += len
        }
        guard lines >= 4, let top = counts.max(by: { $0.value < $1.value }) else { return documentBodySize }
        return max(documentBodySize, top.key)
    }

    /// Title pages and half-title pages repeat the book title as a heading; keep it once.
    static func dropRepeatedTitleHeadings(blocks: [Block], title: String) -> [Block] {
        func norm(_ s: String) -> String {
            s.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        // Papers legitimately repeat subsection names; only books have title and half-title pages.
        guard (blocks.compactMap(\.pageIndex).max() ?? 0) >= 40 else { return blocks }
        let titleKey = norm(title)
        var seen = Set<String>()
        var out: [Block] = []
        for b in blocks {
            if case .heading(_, _, let text) = b.kind, (b.pageIndex ?? 0) < 12 {
                let key = norm(text)
                if key.count >= 6 {
                    let isFrontTitle = b.pageIndex == 0 && b.role == .front
                    let echoesTitle = !titleKey.isEmpty && (titleKey.hasPrefix(key) || key.hasPrefix(titleKey))
                    if !isFrontTitle && (seen.contains(key) || echoesTitle) { continue }
                    seen.insert(key)
                }
            }
            out.append(b)
        }
        return out
    }

    // MARK: - Front Matter

    private struct FrontMatterResult {
        var title: String?
        var authors: [String]
        var frontBlocks: [BlockKind]
        var consumedLineIDs: Set<Int>
    }

    private static func extractFrontMatter(from page: PageProcessedElements, bodyFontSize: CGFloat) -> FrontMatterResult {
        let topLines: [ExtractedLine] = page.orderedElements.compactMap { el in
            guard case .line(let l) = el.kind else { return nil }
            return l.midY > page.pageBounds.height * 0.45 ? l : nil
        }
        guard !topLines.isEmpty else { return FrontMatterResult(title: nil, authors: [], frontBlocks: [], consumedLineIDs: []) }

        // Title = largest font lines in top half of page 0
        let maxFont = topLines.map(\.fontSize).max() ?? bodyFontSize
        var titleLines: [ExtractedLine] = []
        var seenAbstractOrSection = false
        for line in topLines {
            let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.lowercased() == "abstract" || t.range(of: #"^1\s+[A-Z]"#, options: .regularExpression) != nil {
                seenAbstractOrSection = true
                break
            }
            if line.fontSize >= max(maxFont - 1.2, bodyFontSize * 1.2) {
                titleLines.append(line)
            } else if !titleLines.isEmpty {
                break
            }
        }
        _ = seenAbstractOrSection

        var consumed = Set(titleLines.map(\.id))
        let titleText = titleLines.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: " ")

        // Authors & affiliations below title until Abstract / section 1 / long paragraph
        var authorLines: [ExtractedLine] = []
        var affiliationLines: [ExtractedLine] = []
        if let lastTitle = titleLines.last {
            let belowTitle = topLines.filter { $0.midY < lastTitle.minY && !consumed.contains($0.id) }
            var inAffiliations = false
            for line in belowTitle {
                let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.lowercased() == "abstract" || t.lowercased().hasPrefix("abstract—") || t.range(of: #"^1\s+[A-Z]"#, options: .regularExpression) != nil {
                    break
                }
                if t.count > 110 && !t.contains(",") { break } // body prose
                if t.contains("@") || t.lowercased().contains("university") || t.lowercased().contains("institute")
                    || t.lowercased().contains("singapore") || t.lowercased().contains("department")
                    || t.lowercased().contains("school of") {
                    inAffiliations = true
                }
                if !inAffiliations && authorLines.count < 5 && (line.fontSize >= bodyFontSize * 0.95 || line.isBold || t.contains(",")) {
                    authorLines.append(line)
                    consumed.insert(line.id)
                } else if inAffiliations && affiliationLines.count < 8 {
                    affiliationLines.append(line)
                    consumed.insert(line.id)
                } else {
                    break
                }
            }
        }

        let authors = parseAuthors(from: authorLines)
        var frontBlocks: [BlockKind] = []
        if !titleText.isEmpty {
            frontBlocks.append(.heading(level: 1, number: nil, text: titleText))
        }
        if !authors.isEmpty {
            frontBlocks.append(.paragraph([.text(authors.joined(separator: ", "))]))
        }
        if !affiliationLines.isEmpty {
            let affText = affiliationLines.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n")
            frontBlocks.append(.paragraph([.text(affText)]))
        }

        return FrontMatterResult(
            title: titleText.isEmpty ? nil : titleText,
            authors: authors,
            frontBlocks: frontBlocks,
            consumedLineIDs: consumed
        )
    }

    private static func parseAuthors(from lines: [ExtractedLine]) -> [String] {
        guard !lines.isEmpty else { return [] }
        // Build text skipping superscript affiliation markers
        let rawPieces = lines.map { line -> String in
            line.spans.filter { !$0.isSuperscript }.map(\.text).joined()
        }
        var joined = rawPieces.joined(separator: " ")
        joined = joined.replacingOccurrences(of: #"[*†‡§¶♦♠♣]"#, with: "", options: .regularExpression)
        joined = joined.replacingOccurrences(of: #"\band\b"#, with: ",", options: .regularExpression)
        return joined
            .split(separator: ",")
            .map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: #"\d+$"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { $0.count >= 3 && $0.contains(" ") }
    }

    // MARK: - Headings & Roles

    private static func resolveTitleCasing(extracted: String, metadataTitle: String?) -> String {
        guard let meta = metadataTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !meta.isEmpty else {
            return extracted
        }
        let normExt = extracted.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normMeta = meta.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if normExt.lowercased() == normMeta.lowercased() {
            return normMeta
        }
        return extracted
    }

    private struct RunInHeadingMatch {
        var headingText: String
        var remainderLine: ExtractedLine
    }

    private static func parseRunInHeading(
        line: ExtractedLine,
        bodyFontSize: CGFloat,
        currentRole: BlockRole
    ) -> RunInHeadingMatch? {
        guard currentRole != .references else { return nil }
        let fullTrim = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fullTrim.isEmpty else { return nil }
        guard !isBulletOrOrderedStart(fullTrim) else { return nil }
        guard fullTrim.range(of: #"^(?:Figure|Fig\.|Table)\s+"#, options: .regularExpression) == nil else { return nil }
        guard !fullTrim.contains("://") else { return nil }

        // Collect leading bold spans (allowing whitespace between bold spans, e.g. "R2V" + "UL " + "vs. ...")
        var boldEndIdx = 0
        var sawBold = false
        for (idx, span) in line.spans.enumerated() {
            let trimmed = span.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if sawBold { boldEndIdx = idx + 1 }
                continue
            }
            if span.isBold && span.fontSize >= bodyFontSize * 0.75 {
                sawBold = true
                boldEndIdx = idx + 1
            } else {
                break
            }
        }

        guard sawBold, boldEndIdx < line.spans.count else { return nil }

        // Must have non-whitespace non-bold body text remaining on the same line
        let remainingSpansRaw = Array(line.spans[boldEndIdx...])
        let remainingNonWS = remainingSpansRaw.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainingNonWS.isEmpty else { return nil }

        let boldPrefix = line.spans[..<boldEndIdx].map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard boldPrefix.hasSuffix(".") else { return nil }

        let headingText = String(boldPrefix.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        guard headingText.count >= 2, headingText.count <= 100 else { return nil }
        let words = headingText.split(separator: " ")
        guard words.count >= 1, words.count <= 12 else { return nil }
        guard isPlausibleHeadingText(headingText) else { return nil }
        let lowerHeading = headingText.lowercased()
        let abbrevEndings = ["et al", "e.g", "i.e", "fig", "eq", "sec", "vol", "no", "pp"]
        if abbrevEndings.contains(where: { lowerHeading.hasSuffix($0) }) { return nil }

        // Build remainder line without the bold prefix
        var remainderSpans: [ExtractedSpan] = []
        var trimmingLeadingWS = true
        for var s in remainingSpansRaw {
            if trimmingLeadingWS {
                let dropped = String(s.text.drop(while: { $0 == " " || $0 == "\t" }))
                if dropped.isEmpty { continue }
                s.text = dropped
                trimmingLeadingWS = false
            }
            remainderSpans.append(s)
        }
        guard !remainderSpans.isEmpty else { return nil }

        var remLine = line
        remLine.spans = remainderSpans
        remLine.text = remainderSpans.map(\.text).joined()
        remLine.isBold = false
        return RunInHeadingMatch(headingText: headingText, remainderLine: remLine)
    }

    struct HeadingMatch {
        var level: Int
        var number: String?
        var text: String
    }

    private static func parseHeading(line: ExtractedLine, bodyFontSize: CGFloat, currentRole: BlockRole) -> HeadingMatch? {
        let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 140 else { return nil }
        guard !isBulletOrOrderedStart(t) else { return nil }
        // Headings don't usually end in sentence punctuation
        if t.hasSuffix(".") && !t.lowercased().hasPrefix("appendix") { return nil }
        guard isPlausibleHeadingText(t) else { return nil }

        // Numbered: "3.2.1 ..." -> level 3, "3.2 ..." -> level 2, "1 ..." -> level 1
        if let m = matchRegex(#"^(\d+\.\d+\.\d+)\s+([A-Za-z].*)$"#, in: t) {
            if line.isBold || line.fontSize >= bodyFontSize * 0.98 {
                return HeadingMatch(level: 3, number: m[1], text: m[2])
            }
        }
        if let m = matchRegex(#"^(\d+\.\d+)\s+([A-Za-z].*)$"#, in: t) {
            if line.isBold || line.fontSize >= bodyFontSize * 1.02 {
                return HeadingMatch(level: 2, number: m[1], text: m[2])
            }
        }
        if let m = matchRegex(#"^(\d+)\.?\s+([A-Z][A-Za-z0-9\s:,\-–—/()]+)$"#, in: t) {
            if (line.isBold || line.fontSize >= bodyFontSize * 1.05) && m[2].count >= 3 && m[2].split(separator: " ").count <= 14 {
                return HeadingMatch(level: 1, number: m[1], text: m[2])
            }
        }

        // Appendix letter numbering: "A Appendix", "A.1 Preference Dataset"
        if let m = matchRegex(#"^([A-Z]\.\d+)\s+([A-Za-z].*)$"#, in: t),
           currentRole == .references || currentRole == .appendix || line.isBold {
            return HeadingMatch(level: 2, number: m[1], text: m[2])
        }
        if let m = matchRegex(#"^([A-Z])\s+(Appendix.*)$"#, in: t),
           currentRole == .references || currentRole == .appendix || line.isBold {
            return HeadingMatch(level: 1, number: m[1], text: m[2])
        }

        // IEEE Roman numerals: "I. INTRODUCTION"
        if let m = matchRegex(#"^([IVX]+)\.\s+([A-Z][A-Z\s\-:]+)$"#, in: t), line.isBold || line.fontSize >= bodyFontSize {
            return HeadingMatch(level: 1, number: m[1], text: m[2])
        }

        // Standard unnumbered section headings
        let lower = t.lowercased()
        let unnumberedSections: Set<String> = [
            "abstract", "introduction", "related work", "background", "methodology",
            "method", "approach", "experimental setup", "experiments", "evaluation",
            "results", "discussion", "threats to validity", "conclusion", "conclusions",
            "acknowledgements", "acknowledgments", "references", "bibliography", "appendix"
        ]
        if unnumberedSections.contains(lower) && (line.isBold || line.fontSize >= bodyFontSize * 0.98) {
            return HeadingMatch(level: 1, number: nil, text: t)
        }

        // General bold/larger standalone short line (not a list/URL/caption)
        if (line.fontSize >= bodyFontSize * 1.12 || (line.isBold && line.fontSize >= bodyFontSize))
            && t.split(separator: " ").count <= 12
            && !t.contains("://")
            && t.range(of: #"^(?:Figure|Fig\.|Table)\s+"#, options: .regularExpression) == nil
            && currentRole != .references {
            return HeadingMatch(level: line.fontSize >= bodyFontSize * 1.15 ? 1 : 2, number: nil, text: t)
        }

        return nil
    }

    private static func nextRole(forHeading text: String, number: String?, currentRole: BlockRole) -> BlockRole {
        let lower = text.lowercased()
        if lower == "abstract" { return .abstract }
        if lower == "references" || lower == "bibliography" { return .references }
        if lower.contains("acknowledg") { return .acknowledgements }
        if lower.hasPrefix("appendix") || (currentRole == .references && (number?.first?.isLetter == true)) {
            return .appendix
        }
        // Acknowledgements are one short section: the next ordinary heading is content again
        // (in books the acknowledgements sit in the front matter, before chapter 1).
        if currentRole == .front || currentRole == .abstract || currentRole == .acknowledgements {
            return .body
        }
        return currentRole
    }

    /// Back-matter roles (references, appendix) are sticky: everything after them is skipped by
    /// speech. A long document that "enters" them in its first pages has only hit a table of
    /// contents entry ("Appendixes" on page 2 of a report). Keep that one section as it is and
    /// read the rest as body again, until a real "Appendix ..." / "References" heading.
    static func repairEarlyBackMatter(blocks: [Block]) -> [Block] {
        let pageCount = (blocks.compactMap(\.pageIndex).max() ?? 0) + 1
        guard pageCount >= 20 else { return blocks }
        let earlyLimit = max(3, pageCount / 5)
        var out = blocks
        var i = 0
        while i < out.count {
            let role = out[i].role
            guard role == .references || role == .appendix,
                  (out[i].pageIndex ?? 0) < earlyLimit else { i += 1; continue }
            // Skip past the section that started the run.
            var j = i + 1
            while j < out.count, out[j].role == role, !isHeading(out[j]) { j += 1 }
            while j < out.count, out[j].role == role {
                if case .heading(_, let number, let text) = out[j].kind,
                   nextRole(forHeading: text, number: number, currentRole: .body) != .body {
                    break   // a real back-matter heading: the run stays from here
                }
                out[j].role = .body
                j += 1
            }
            i = j
        }
        return out
    }

    private static func isHeading(_ block: Block) -> Bool {
        if case .heading = block.kind { return true }
        return false
    }

    // MARK: - Column Metrics & Paragraph Grouping

    private struct ColumnMetrics {
        var leftEdge: CGFloat
        var rightEdge: CGFloat
        var midLeftEdge: CGFloat
        var midRightEdge: CGFloat
        var gutterX: CGFloat?
    }

    private static func computeColumnMetrics(elements: [PageElement], layout: ColumnLayout, pageWidth: CGFloat) -> ColumnMetrics {
        let lines: [ExtractedLine] = elements.compactMap {
            if case .line(let l) = $0.kind { return l }
            return nil
        }
        switch layout {
        case .singleColumn:
            let minXs = lines.map(\.minX).sorted()
            let maxXs = lines.map(\.maxX).sorted()
            let left = minXs.isEmpty ? pageWidth * 0.1 : minXs[minXs.count / 10]
            let right = maxXs.isEmpty ? pageWidth * 0.9 : maxXs[(maxXs.count * 9) / 10]
            return ColumnMetrics(leftEdge: left, rightEdge: right, midLeftEdge: left, midRightEdge: right, gutterX: nil)
        case .twoColumn(let gutterX):
            let lLines = lines.filter { $0.midX <= gutterX }
            let rLines = lines.filter { $0.midX > gutterX }
            let lMin = lLines.map(\.minX).sorted()
            let lMax = lLines.map(\.maxX).sorted()
            let rMin = rLines.map(\.minX).sorted()
            let rMax = rLines.map(\.maxX).sorted()
            return ColumnMetrics(
                leftEdge: lMin.isEmpty ? pageWidth * 0.08 : lMin[lMin.count / 10],
                rightEdge: lMax.isEmpty ? gutterX - 8 : lMax[(lMax.count * 9) / 10],
                midLeftEdge: rMin.isEmpty ? gutterX + 8 : rMin[rMin.count / 10],
                midRightEdge: rMax.isEmpty ? pageWidth * 0.92 : rMax[(rMax.count * 9) / 10],
                gutterX: gutterX
            )
        }
    }

    private static func columnEdges(for line: ExtractedLine, metrics: ColumnMetrics) -> (left: CGFloat, right: CGFloat) {
        if let g = metrics.gutterX {
            return line.midX <= g ? (metrics.leftEdge, metrics.rightEdge) : (metrics.midLeftEdge, metrics.midRightEdge)
        }
        return (metrics.leftEdge, metrics.rightEdge)
    }

    private static func shouldBreakParagraph(
        prev: ExtractedLine,
        next: ExtractedLine,
        colMetrics: ColumnMetrics,
        bodyFontSize: CGFloat,
        role: BlockRole,
        inList: Bool = false,
        prevPrev: ExtractedLine? = nil
    ) -> Bool {
        // Crossed column or large vertical jump -> new paragraph
        if let g = colMetrics.gutterX {
            let prevLeft = prev.midX <= g
            let nextLeft = next.midX <= g
            if prevLeft != nextLeft { return true }
        }
        let vGap = prev.minY - next.maxY
        if vGap > max(prev.fontSize, next.fontSize) * 0.85 || vGap < -prev.fontSize {
            return true
        }

        let prevTrim = prev.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prevEndsSentence = prevTrim.last.map { ".?!:\")”".contains($0) } ?? false

        // List item start breaks only when starting a list after a sentence/colon or continuing a list with a gap,
        // NOT when an inline "(1) ... (2) ..." appears mid-sentence.
        let nextTrim = next.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isBulletOrOrderedStart(nextTrim) {
            let nextIsBullet = isBulletStart(nextTrim)
            if nextIsBullet {
                return !inList
            }
            let hasInlineSecond = nextTrim.range(of: #"\s+\(2\)\s+"#, options: .regularExpression) != nil
            if !hasInlineSecond && (prevEndsSentence || inList) {
                return false
            }
        }

        // Monospace transition breaks
        let prevMono = prev.spans.allSatisfy { $0.isMonospace || $0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        let nextMono = next.spans.allSatisfy { $0.isMonospace || $0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        if prevMono != nextMono { return true }

        let (colLeft, colRight) = columnEdges(for: next, metrics: colMetrics)

        if role == .references {
            // In references: numbered [N] start or unindented start after indented/short prev line starts new ref
            if nextTrim.range(of: #"^\[\d+\]\s+"#, options: .regularExpression) != nil { return true }
            if next.minX <= colLeft + 4 && (prev.minX > colLeft + 6 || prev.maxX < colRight - 22) && prevEndsSentence {
                return true
            }
            return false
        }

        // Inside a hanging-indent list item, continuation lines share prev's indent and must NOT trigger a paragraph break
        if inList && abs(next.minX - prev.minX) <= 3.5 && prev.minX > colLeft + 4 {
            return false
        }

        // Indented first line of new paragraph (common in two-column LaTeX papers)
        if next.minX - colLeft >= 6.0 && (prevEndsSentence || prev.maxX < colRight - 15) {
            return true
        }
        // Short line ending a sentence
        if prev.maxX < colRight - 35 && prevEndsSentence {
            return true
        }
        // Line stops well short of the edge although the next word would have fit
        if !inList, role != .front, role != .abstract,
           nextWordWouldHaveFit(prev: prev, prevPrev: prevPrev, next: next, colRight: colRight, prevEndsSentence: prevEndsSentence) {
            return true
        }

        return false
    }

    /// "Would the next word have fit?" A typesetter breaks a line only when the next word does not fit,
    /// so a line that ends far short of the column edge while the next line's first word would have fit
    /// in the gap ends its paragraph. Justified text never gets here (its lines reach the edge), and the
    /// test stays silent when the answer is unreliable: a hyphen-broken word, an unmeasurable first word
    /// (math, scripts), a block that is simply narrower than the column (abstract, quote, text wrapped
    /// around a float: the line before also stops at the same x), or a lowercase continuation after a
    /// line with no closing punctuation.
    static func nextWordWouldHaveFit(
        prev: ExtractedLine,
        prevPrev: ExtractedLine?,
        next: ExtractedLine,
        colRight: CGFloat,
        prevEndsSentence: Bool
    ) -> Bool {
        let prevTrim = prev.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = prevTrim.last, last != "-", last != "\u{00AD}" else { return false }
        let gap = colRight - prev.maxX
        // "Well short": more than two and a half ems of room.
        guard gap >= prev.fontSize * 2.5 else { return false }
        guard let wordWidth = firstWordWidth(of: next) else { return false }
        let space = prev.fontSize * 0.25
        // Fit with 15% slack and 2 pt, since the width is measured on a different line.
        guard gap > (wordWidth + space) * 1.15 + 2 else { return false }
        if let pp = prevPrev, abs(pp.maxX - prev.maxX) <= 4, colRight - pp.maxX >= prev.fontSize * 2.5 {
            return false
        }
        if !prevEndsSentence, let first = next.text.trimmingCharacters(in: .whitespacesAndNewlines).first,
           first.isLetter, first.isLowercase {
            return false
        }
        return true
    }

    /// Width in points of the first word on a line, measured from its spans (proportional to the
    /// characters taken from each span); nil when it cannot be trusted: no spans, a word that is
    /// not plain text, or one set in a math font or as a script.
    static func firstWordWidth(of line: ExtractedLine) -> CGFloat? {
        var width: CGFloat = 0
        var chars = 0
        var finished = false
        for span in line.spans {
            guard !span.text.isEmpty, span.bounds.width > 0 else { continue }
            let perChar = span.bounds.width / CGFloat(span.text.count)
            var taken = 0
            for ch in span.text {
                if ch.isWhitespace {
                    if taken > 0 || chars > 0 { finished = true; break }
                    continue
                }
                taken += 1
            }
            if taken > 0 {
                if span.isMathFont || span.isSuperscript || span.isSubscript { return nil }
                width += perChar * CGFloat(taken)
                chars += taken
            }
            if finished { break }
        }
        guard chars > 0, chars <= 24 else { return nil }
        return width
    }

    private static func buildProseBlocks(
        lines: [ExtractedLine],
        colMetrics: ColumnMetrics,
        bodyFontSize: CGFloat,
        footnoteMarks: [String: String],
        currentRole: BlockRole,
        allowSingleOrderedContinuation: Bool = false,
        vocabulary: DocumentVocabulary? = nil
    ) -> [BlockKind] {
        // Check for pure monospace code block
        let monoLineCount = lines.filter { l in
            let nonWS = l.spans.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            return !nonWS.isEmpty && nonWS.filter(\.isMonospace).count * 2 >= nonWS.count
        }.count
        if monoLineCount == lines.count && lines.count >= 2 {
            let codeText = lines.map { $0.text }.joined(separator: "\n")
            return [.code(caption: nil, text: codeText)]
        }

        // Check for list items
        let firstTrim = lines[0].text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isBulletOrOrderedStart(firstTrim) {
            let ordered = firstTrim.range(of: #"^(?:\d+[.)]|\(\d+\)|[a-z]\))"#, options: .regularExpression) != nil
            let hasInlineSecond = firstTrim.range(of: #"\s+\(2\)\s+"#, options: .regularExpression) != nil
            if !(ordered && hasInlineSecond) {
                var items: [[ExtractedLine]] = []
                for line in lines {
                    let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if isBulletOrOrderedStart(t) {
                        items.append([stripListMarker(line)])
                    } else if !items.isEmpty {
                        items[items.count - 1].append(line)
                    }
                }
                // Keep single-item ordered paragraphs unless clearly a multi-item list (or continuation of an ordered list)
                if !ordered || items.count >= 2 || allowSingleOrderedContinuation || firstTrim.range(of: #"^(?:1\.|\(1\))\s+"#, options: .regularExpression) != nil {
                    return [.list(ordered: ordered, items: items.map { InlineBuilder.buildInlines(from: $0, footnoteMarks: footnoteMarks, vocabulary: vocabulary) })]
                }
            }
        }

        let inlines = InlineBuilder.buildInlines(from: lines, footnoteMarks: footnoteMarks, vocabulary: vocabulary)
        if inlines.isEmpty { return [] }
        return [.paragraph(inlines)]
    }

    private static func buildReferenceBlocks(
        lines: [ExtractedLine],
        colMetrics: ColumnMetrics,
        footnoteMarks: [String: String],
        vocabulary: DocumentVocabulary? = nil
    ) -> [BlockKind] {
        var entries: [[ExtractedLine]] = []
        let colLeftBase = colMetrics.leftEdge

        for line in lines {
            let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let (colLeft, _) = columnEdges(for: line, metrics: colMetrics)
            let startsBracket = t.range(of: #"^\[\d+\]\s*"#, options: .regularExpression) != nil
            let startsAuthor = line.minX <= colLeft + 4 && t.range(of: #"^[A-Z][A-Za-z\-']+,"#, options: .regularExpression) != nil

            if entries.isEmpty || startsBracket || (startsAuthor && (entries.last?.last?.minX ?? colLeftBase) > colLeft + 6) {
                entries.append([line])
            } else {
                entries[entries.count - 1].append(line)
            }
        }

        return entries.map { entryLines in
            let firstText = entryLines[0].text.trimmingCharacters(in: .whitespacesAndNewlines)
            var label: String?
            var linesToUse = entryLines
            if let m = matchRegex(#"^(\[\d+\])\s*(.*)$"#, in: firstText) {
                label = m[1]
                var firstLine = entryLines[0]
                if let range = firstLine.text.range(of: m[1]) {
                    let prefixLen = firstLine.text.distance(from: firstLine.text.startIndex, to: range.upperBound)
                    var remaining = prefixLen
                    firstLine.spans = firstLine.spans.compactMap { s -> ExtractedSpan? in
                        if remaining <= 0 { return s }
                        if s.text.count <= remaining { remaining -= s.text.count; return nil }
                        var copy = s
                        copy.text = String(s.text.dropFirst(remaining)).trimmingCharacters(in: .whitespaces)
                        remaining = 0
                        return copy.text.isEmpty ? nil : copy
                    }
                }
                linesToUse[0] = firstLine
            }
            let content = InlineBuilder.buildInlines(from: linesToUse, footnoteMarks: footnoteMarks, vocabulary: vocabulary)
            return .reference(label: label, content: content)
        }
    }

    private static func isBulletStart(_ t: String) -> Bool {
        t.range(of: #"^(?:[•·∙◦▪‣●○■□⁃∗]|–\s+|-\s+)"#, options: .regularExpression) != nil
    }

    private static func isBulletOrOrderedStart(_ t: String) -> Bool {
        t.range(of: #"^(?:[•·∙◦▪‣●○■□⁃∗]|–\s+|-\s+|\d{1,2}\.\s+|\(\d{1,2}\)\s+)"#, options: .regularExpression) != nil
    }

    /// Rejoins a paragraph that a column or page break cut mid-sentence (often with a footnote,
    /// figure or table in between): the earlier part ends without terminal punctuation and the
    /// later part starts lowercase. Floats stay after the rejoined paragraph; never merges across
    /// equations, headings or lists, where "where ..." legitimately starts a new block.
    static func mergeContinuationParagraphs(blocks: [Block], vocabulary: DocumentVocabulary? = nil) -> [Block] {
        var out: [Block] = []
        var openParagraph: Int?
        for block in blocks {
            switch block.kind {
            case .paragraph(let inlines):
                if let pi = openParagraph, out[pi].role == block.role,
                   case .paragraph(let prevInlines) = out[pi].kind,
                   isContinuation(previous: prevInlines.displayText, next: inlines.displayText) {
                    out[pi].kind = .paragraph(joinParagraphInlines(prevInlines, inlines, vocabulary: vocabulary))
                    continue
                }
                out.append(block)
                openParagraph = out.count - 1
            case .figure, .table:
                out.append(block)
            default:
                out.append(block)
                openParagraph = nil
            }
        }
        return out
    }

    static func isContinuation(previous: String, next: String) -> Bool {
        let prev = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        let nxt = next.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = prev.last, let first = nxt.first else { return false }
        if ".!?:".contains(last) { return false }
        return first.isLetter && first.isLowercase
    }

    private static func joinParagraphInlines(_ prev: [Inline], _ next: [Inline], vocabulary: DocumentVocabulary?) -> [Inline] {
        guard let tail = prev.last, let head = next.first else { return prev + next }
        if case .text(let a, let style) = tail, case .text(let b, let headStyle) = head, style == headStyle {
            return prev.dropLast() + [.text(Dehyphenator.join(previous: a, next: b, vocabulary: vocabulary), style: style)] + next.dropFirst()
        }
        return prev + [.text(" ", style: [])] + next
    }

    /// LaTeX \textsc{R2Vul} reaches the PDF text layer as "R2VUL". When the title carries the
    /// mixed-case spelling of a name (title casing comes from PDF metadata), use it everywhere so
    /// the reader shows "R2Vul" and speech says "R 2 Vul" instead of spelling out letters.
    static func restoreSmallCapsNames(blocks: [Block], title: String) -> [Block] {
        var names: [String: String] = [:]
        for token in title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            let word = String(token)
            guard word.count >= 3, word.contains(where: \.isUppercase), word.contains(where: \.isLowercase) else { continue }
            names[word.uppercased()] = word
        }
        guard !names.isEmpty else { return blocks }
        let regexes: [(NSRegularExpression, String)] = names.compactMap { caps, mixed in
            guard let re = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: caps) + "(?![A-Za-z])") else { return nil }
            return (re, NSRegularExpression.escapedTemplate(for: mixed))
        }
        func fix(_ s: String) -> String {
            var out = s
            for (re, template) in regexes {
                out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
            }
            return out
        }
        func fix(_ inlines: [Inline]) -> [Inline] {
            inlines.map { inline in
                if case .text(let t, let style) = inline { return .text(fix(t), style: style) }
                return inline
            }
        }
        return blocks.map { block in
            var b = block
            switch block.kind {
            case .heading(let level, let number, let text):
                b.kind = .heading(level: level, number: number, text: fix(text))
            case .paragraph(let inlines):
                b.kind = .paragraph(fix(inlines))
            case .list(let ordered, let items):
                b.kind = .list(ordered: ordered, items: items.map(fix))
            case .figure(var figure):
                figure.caption = fix(figure.caption)
                b.kind = .figure(figure)
            case .table(var table):
                table.caption = fix(table.caption)
                table.rows = table.rows.map { row in row.map { cell in var c = cell; c.content = fix(c.content); return c } }
                b.kind = .table(table)
            default:
                break
            }
            return b
        }
    }

    private static func coalesceAdjacentLists(blocks: [Block]) -> [Block] {
        var merged: [Block] = []
        for block in blocks {
            if case .list(let ord, let items) = block.kind,
               let last = merged.last,
               last.role == block.role,
               case .list(let prevOrd, let prevItems) = last.kind,
               prevOrd == ord {
                merged[merged.count - 1].kind = .list(ordered: ord, items: prevItems + items)
            } else {
                merged.append(block)
            }
        }
        return merged.enumerated().map { idx, b in
            var copy = b
            copy.id = "b\(idx)"
            return copy
        }
    }

    private static func stripListMarker(_ line: ExtractedLine) -> ExtractedLine {
        let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let m = t.range(of: #"^(?:[•·∙◦▪‣●○■□⁃∗]|–\s+|-\s+|\d{1,2}\.\s+|\(\d{1,2}\)\s+)\s*"#, options: .regularExpression) else {
            return line
        }
        let dropCount = t.distance(from: t.startIndex, to: m.upperBound)
        var copy = line
        var remaining = dropCount + (line.text.prefix(while: { $0 == " " }).count)
        copy.spans = line.spans.compactMap { s -> ExtractedSpan? in
            if remaining <= 0 { return s }
            if s.text.count <= remaining { remaining -= s.text.count; return nil }
            var c = s
            c.text = String(s.text.dropFirst(remaining))
            remaining = 0
            return c
        }
        copy.text = copy.spans.map(\.text).joined()
        return copy
    }

    private static func resolveCrossReferences(blocks: [Block]) -> [Block] {
        var targets: [String: String] = [:]
        for b in blocks {
            switch b.kind {
            case .figure(let f):
                if let lbl = f.label {
                    targets[lbl.lowercased()] = b.id
                    if let num = lbl.split(separator: " ").last {
                        targets["fig. \(num.lowercased())"] = b.id
                        targets["figure \(num.lowercased())"] = b.id
                    }
                }
            case .table(let t):
                if let lbl = t.label {
                    targets[lbl.lowercased()] = b.id
                    if let num = lbl.split(separator: " ").last {
                        targets["table \(num.lowercased())"] = b.id
                    }
                }
            case .equation(let e):
                if let num = e.number {
                    let bare = num.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
                    targets["eq. \(num)"] = b.id
                    targets["eq. \(bare)"] = b.id
                    targets["equation \(bare)"] = b.id
                    targets["equation \(num)"] = b.id
                }
            case .heading(_, let num, _):
                if let num {
                    targets["section \(num.lowercased())"] = b.id
                    targets["sec. \(num.lowercased())"] = b.id
                    if num.first?.isLetter == true {
                        targets["appendix \(num.lowercased())"] = b.id
                    }
                }
            default:
                break
            }
        }

        func mapInlines(_ inlines: [Inline]) -> [Inline] {
            inlines.map { inline in
                if case .crossRef(let display, _) = inline {
                    let normalized = display.lowercased().replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    return .crossRef(display: display, targetBlockID: targets[normalized])
                }
                return inline
            }
        }

        return blocks.map { block in
            var b = block
            switch b.kind {
            case .paragraph(let inlines):
                b.kind = .paragraph(mapInlines(inlines))
            case .list(let ordered, let items):
                b.kind = .list(ordered: ordered, items: items.map(mapInlines))
            case .table(var tbl):
                tbl.caption = mapInlines(tbl.caption)
                tbl.notes = tbl.notes.map(mapInlines)
                b.kind = .table(tbl)
            case .figure(var fig):
                fig.caption = mapInlines(fig.caption)
                b.kind = .figure(fig)
            case .reference(let label, let content):
                b.kind = .reference(label: label, content: mapInlines(content))
            default:
                break
            }
            return b
        }
    }

    private static func matchRegex(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) else {
            return nil
        }
        let ns = text as NSString
        return (0..<match.numberOfRanges).map { idx in
            let r = match.range(at: idx)
            return r.location != NSNotFound ? ns.substring(with: r) : ""
        }
    }
}

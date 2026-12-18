import CoreGraphics
import Foundation
import PaperModel
import Testing
@testable import PDFImport

private func heurLine(
    id: Int,
    pageIndex: Int = 0,
    text: String,
    x: CGFloat = 54,
    y: CGFloat = 500,
    width: CGFloat,
    fontSize: CGFloat = 10,
    isBold: Bool = false,
    isMathFont: Bool = false
) -> ExtractedLine {
    let bounds = CGRect(x: x, y: y, width: width, height: fontSize)
    let span = ExtractedSpan(
        text: text, bounds: bounds, fontSize: fontSize, fontName: "NimbusRomNo9L-Regu",
        isBold: isBold, isItalic: false, isMonospace: false, isMathFont: isMathFont,
        isSuperscript: false, isSubscript: false
    )
    return ExtractedLine(
        id: id, pageIndex: pageIndex, text: text, spans: [span], bounds: bounds,
        fontSize: fontSize, fontName: "NimbusRomNo9L-Regu", isBold: isBold, isRotated: false, insideGraphic: false
    )
}

private func bodyPaper(_ lines: [ExtractedLine]) -> Paper {
    let page = PageProcessedElements(
        pageIndex: 1,
        pageBounds: CGRect(x: 0, y: 0, width: 612, height: 792),
        layout: .singleColumn,
        orderedElements: lines.map { PageElement(bounds: $0.bounds, kind: .line($0)) },
        footnoteMarks: [:]
    )
    return BlockBuilder.buildPaper(pages: [page], footnotes: [], bodyFontSize: 10, arxivID: nil, fallbackTitle: "T")
}

private func paragraphs(_ paper: Paper) -> [String] {
    paper.blocks.compactMap { if case .paragraph(let i) = $0.kind { return i.displayText } else { return nil } }
}

// MARK: - 1. Dehyphenation from the paper's own vocabulary

@Suite("Dehyphenation from the paper's vocabulary")
struct VocabularyDehyphenationTests {
    @Test("Vocabulary counts whole words and mid-line compounds, never line-break fragments")
    func vocabularyTokenizing() {
        let vocab = DocumentVocabulary(lineTexts: [
            "The state-of-the-art method, (Convergence) is fast and conver-",
            "gence points are not words. Next cross-",
            "lingual runs",
        ])
        #expect(vocab.compoundCount("state-of-the-art") == 1)
        #expect(vocab.wordCount("convergence") == 1)      // case-folded, punctuation trimmed
        #expect(vocab.wordCount("method") == 1)
        #expect(vocab.wordCount("conver") == 0)            // fragment before the break
        #expect(vocab.wordCount("gence") == 0)             // fragment after the break
        #expect(vocab.compoundCount("cross-lingual") == 0) // only ever seen broken across lines
    }

    @Test("A word printed whole elsewhere is joined")
    func joinsWordSeenWhole() {
        let vocab = DocumentVocabulary(lineTexts: ["Zorblation is slow.", "We study zorbla-"])
        #expect(Dehyphenator.join(previous: "We study zorbla-", next: "tion", vocabulary: vocab) == "We study zorblation")
    }

    @Test("The paper's own spelling beats the spell-checker heuristics")
    func vocabularyBeatsSpellChecker() {
        // "cross" is a compound prefix and "entropy" a word, so the heuristic keeps the hyphen...
        #expect(Dehyphenator.join(previous: "the cross-", next: "entropy") == "the cross-entropy")
        // ...unless the paper prints the joined form itself.
        let vocab = DocumentVocabulary(lineTexts: ["crossentropy loss", "a crossentropy term"])
        #expect(Dehyphenator.join(previous: "the cross-", next: "entropy", vocabulary: vocab) == "the crossentropy")
    }

    @Test("A hyphenated compound printed with its hyphen inside a line keeps it, including long compounds")
    func keepsCompoundSeenMidLine() {
        let vocab = DocumentVocabulary(lineTexts: ["a flarb-gnix scheme and state-of-the-art results"])
        #expect(Dehyphenator.join(previous: "a flarb-", next: "gnix", vocabulary: vocab) == "a flarb-gnix")
        #expect(Dehyphenator.join(previous: "a state-of-the-", next: "art", vocabulary: vocab) == "a state-of-the-art")
    }

    @Test("Unknown words fall back to the spell checker")
    func fallbackToSpellChecker() {
        let vocab = DocumentVocabulary(lineTexts: ["nothing relevant here"])
        #expect(Dehyphenator.join(previous: "We detect vulner-", next: "ability", vocabulary: vocab) == "We detect vulnerability")
    }

    @Test("buildPaper builds the vocabulary once from all lines and uses it across paragraphs")
    func endToEnd() {
        let lines = [
            heurLine(id: 0, text: "1 Introduction", y: 600, width: 100, fontSize: 11, isBold: true),
            heurLine(id: 1, text: "We use the flarb-gnix scheme with conver-", y: 580, width: 246),
            heurLine(id: 2, text: "gence guarantees and the old flarb-", y: 568, width: 246),
            heurLine(id: 3, text: "gnix estimate. Convergence holds for the", y: 556, width: 246),
            heurLine(id: 4, text: "state-of-the-art solver and the shared", y: 544, width: 246),
        ]
        let text = paragraphs(bodyPaper(lines)).joined(separator: " ")
        #expect(text.contains("convergence guarantees"))
        #expect(text.contains("old flarb-gnix estimate"))
    }
}

// MARK: - 2. "Would the next word have fit?"

@Suite("Paragraph end: would the next word have fit")
struct NextWordFitTests {
    @Test("First word width is measured from the spans")
    func firstWordWidth() {
        let l = heurLine(id: 1, text: "Hello world", width: 110)   // 10 pt per character
        #expect(BlockBuilder.firstWordWidth(of: l) == 50)
        #expect(BlockBuilder.firstWordWidth(of: heurLine(id: 2, text: "x", width: 10, isMathFont: true)) == nil)
    }

    private func fit(prevMaxX: CGFloat, next: String, nextWidth: CGFloat, prevText: String = "ends here.",
                     prevPrevMaxX: CGFloat? = nil) -> Bool {
        let prev = heurLine(id: 1, text: prevText, width: prevMaxX - 54)
        let nextLine = heurLine(id: 2, text: next, width: nextWidth)
        let pp = prevPrevMaxX.map { heurLine(id: 0, text: "earlier", width: $0 - 54) }
        return BlockBuilder.nextWordWouldHaveFit(
            prev: prev, prevPrev: pp, next: nextLine, colRight: 300,
            prevEndsSentence: prevText.last.map { ".?!:\")”".contains($0) } ?? false
        )
    }

    @Test("A line well short of the edge, with room for the next word, ends the paragraph")
    func shortWithRoom() {
        #expect(fit(prevMaxX: 200, next: "The quick brown fox", nextWidth: 95))
    }

    @Test("Justified lines reaching the edge never trigger")
    func justifiedLines() {
        #expect(!fit(prevMaxX: 298, next: "The quick brown fox", nextWidth: 95))
        #expect(!fit(prevMaxX: 280, next: "The quick brown fox", nextWidth: 95))   // under 2.5 em of room
    }

    @Test("A next word that would not have fit means the line was simply wrapped")
    func wordTooWide() {
        // 20 characters at 5 pt = 100 pt, gap only 60 pt.
        #expect(!fit(prevMaxX: 240, next: "Internationalization is", nextWidth: 115))
    }

    @Test("Hyphen-broken lines, narrower blocks and lowercase continuations are left alone")
    func guards() {
        #expect(!fit(prevMaxX: 200, next: "The quick", nextWidth: 45, prevText: "a hyphen-"))
        // The line before ends at the same x: an indented abstract or text wrapped around a float.
        #expect(!fit(prevMaxX: 200, next: "The quick", nextWidth: 45, prevPrevMaxX: 201))
        #expect(fit(prevMaxX: 200, next: "The quick", nextWidth: 45, prevPrevMaxX: 300))
        // No closing punctuation and the next line continues in lowercase.
        #expect(!fit(prevMaxX: 200, next: "and then some", nextWidth: 65, prevText: "ends here"))
    }

    @Test("buildPaper splits a paragraph at a short line the old rules missed, and keeps wrapped text together")
    func endToEnd() {
        func full(_ id: Int, _ y: CGFloat, _ text: String) -> ExtractedLine { heurLine(id: id, text: text, y: y, width: 246) }
        // Column right edge 300. The line ending at 272 has 28 pt of room: "The" (15 pt) fits, so it ends the paragraph.
        let split = bodyPaper([
            heurLine(id: 0, text: "1 Introduction", y: 600, width: 100, fontSize: 11, isBold: true),
            full(1, 580, "First paragraph text that runs the whole line wide a"),
            full(2, 568, "second line that also runs all the way to the edge."),
            heurLine(id: 3, text: "Third line stops a little short here.", y: 556, width: 218),
            heurLine(id: 4, text: "The next paragraph starts here", y: 544, width: 150),
            full(5, 532, "and carries on across the whole width of the column"),
            full(6, 520, "until it ends."),
        ])
        #expect(paragraphs(split).count == 2)

        // Same geometry but the next word is long (cannot have fit): one paragraph.
        let wrapped = bodyPaper([
            heurLine(id: 0, text: "1 Introduction", y: 600, width: 100, fontSize: 11, isBold: true),
            full(1, 580, "First paragraph text that runs the whole line wide a"),
            full(2, 568, "second line that also runs all the way to the edge."),
            heurLine(id: 3, text: "Third line stops a little short here.", y: 556, width: 218),
            heurLine(id: 4, text: "Internationalization of the paper", y: 544, width: 165),
            full(5, 532, "and carries on across the whole width of the column"),
            full(6, 520, "until it ends."),
        ])
        #expect(paragraphs(wrapped).count == 1)
    }
}

// MARK: - 3. Digit-masked running headers / footers

@Suite("Furniture: digit-masked headers and footers")
struct DigitMaskedFurnitureTests {
    private func pages(count: Int, extra: (Int) -> [ExtractedLine] = { _ in [] }) -> [ExtractedPage] {
        (0..<count).map { p in
            var lines = [
                heurLine(id: 0, pageIndex: p, text: "Proc. ISSTA '27, 2027, \(14 + p)", x: 150, y: 750, width: 200),
                heurLine(id: 1, pageIndex: p, text: "Page \(p + 3) of 12 - Smith et al.", x: 150, y: 30, width: 200),
                heurLine(id: 2, pageIndex: p, text: "Body line number \(p) of the paper.", y: 400, width: 220),
            ]
            lines += extra(p)
            return ExtractedPage(pageIndex: p, pageBounds: CGRect(x: 0, y: 0, width: 612, height: 792),
                                 lines: lines, textOps: [], xobjects: [], vectorClusters: [], horizontalRules: [])
        }
    }

    @Test("Same text with different digits on every page is furniture")
    func digitsMasked() {
        let (filtered, _) = FurnitureFilter.filter(pages: pages(count: 6))
        for page in filtered {
            #expect(page.lines.map(\.text) == ["Body line number \(page.pageIndex) of the paper."])
        }
    }

    @Test("A top-band line on too few pages stays")
    func rareLineStays() {
        let ps = pages(count: 8) { p in
            p == 2 || p == 5 ? [heurLine(id: 9, pageIndex: p, text: "Table \(p) summarises results", x: 150, y: 740, width: 200)] : []
        }
        let (filtered, _) = FurnitureFilter.filter(pages: ps)
        #expect(filtered[2].lines.contains { $0.text.hasPrefix("Table") })
        #expect(filtered[5].lines.contains { $0.text.hasPrefix("Table") })
    }
}

// MARK: - 4. Venue boilerplate

@Suite("Venue boilerplate")
struct VenueBoilerplateTests {
    private func para(_ id: Int, _ text: String, page: Int = 0, role: BlockRole = .body) -> Block {
        Block(id: "b\(id)", kind: .paragraph([.text(text)]), role: role, pageIndex: page)
    }

    private func kept(_ blocks: [Block]) -> [String] {
        VenueBoilerplate.strip(blocks: blocks).map { block in
            switch block.kind {
            case .paragraph(let i): return i.displayText
            case .heading(_, _, let t): return "H:" + t
            default: return "?"
            }
        }
    }

    private let permission = "Permission to make digital or hard copies of all or part of this work for personal or classroom use is granted without fee provided that copies are not made or distributed for profit or commercial advantage and that copies bear this notice and the full citation on the first page. Copyrights for components of this work owned by others than the author(s) must be honored. Abstracting with credit is permitted. To copy otherwise, or republish, to post on servers or to redistribute to lists, requires prior specific permission and/or a fee. Request permissions from permissions@acm.org. ISSTA '27, June 2027, Trondheim, Norway. https://doi.org/10.1145/1234567.1234568"

    @Test("ACM permission block is dropped even though it is long; its copyright, ISBN and DOI lines go with it")
    func acmPermissionBlock() {
        #expect(permission.split(separator: " ").count > 100)
        let out = kept([
            para(0, "We present a tool for testing."),
            para(1, permission),
            para(2, "© 2027 Copyright held by the owner/author(s). Publication rights licensed to ACM."),
            para(3, "ACM ISBN 979-8-4007-1234-5/27/06"),
            para(4, "https://doi.org/10.1145/1234567.1234568"),
            para(5, "1 Introduction continues here with real text."),
        ])
        #expect(out == ["We present a tool for testing.", "1 Introduction continues here with real text."])
    }

    @Test("ACM Reference Format: label alone drops the citation after it; label and citation in one paragraph drop too")
    func acmReferenceFormat() {
        let citation = "Ada Lovelace and Alan Turing. 2027. Testing Machines. In Proc. ISSTA '27. ACM, New York, NY, USA, 12 pages. https://doi.org/10.1145/1234567.1234568"
        #expect(kept([para(0, "Keywords: testing"), para(1, "ACM Reference Format:"), para(2, citation), para(3, "Body text.")])
                == ["Keywords: testing", "Body text."])
        #expect(kept([para(0, "ACM Reference Format: " + citation), para(1, "Body text.")]) == ["Body text."])
        // The follower is only dropped on the same page.
        #expect(kept([para(0, "ACM Reference Format:", page: 0), para(1, "Next page text.", page: 1)]) == ["Next page text."])
    }

    @Test("A bare DOI line without a copyright block before it is body text")
    func loneDOIKept() {
        #expect(kept([para(0, "Code is at"), para(1, "https://doi.org/10.5281/zenodo.123456")]).count == 2)
    }

    @Test("IEEE copyright line, licensed-use stamp and Springer notices")
    func ieeeAndSpringer() {
        let out = kept([
            para(0, "979-8-3503-1234-5/24/$31.00 ©2024 IEEE"),
            para(1, "XXX-X-XXXX-XXXX-X/XX/$31.00 ©20XX IEEE"),
            para(2, "Authorized licensed use limited to: Some University. Downloaded on March 3, 2025 at 10:00:00 UTC from IEEE Xplore. Restrictions apply."),
            para(3, "Results hold. Authorized licensed use limited to: Some University. Downloaded on March 3, 2025 at 10:00:00 UTC from IEEE Xplore. Restrictions apply. More text follows."),
            para(4, "© The Author(s), under exclusive license to Springer Nature Switzerland AG 2024"),
            para(5, "© Springer Nature Switzerland AG 2024"),
            para(6, "© 2024 IEEE. Personal use of this material is permitted. Permission from IEEE must be obtained for all other uses."),
        ])
        #expect(out == ["Results hold. More text follows."])
    }

    @Test("arXiv side stamp that survived as body text")
    func arxivStamp() {
        #expect(kept([para(0, "arXiv:2504.04699v2 [cs.SE] 7 Aug 2025"), para(1, "Body.")]) == ["Body."])
    }

    @Test("Long paragraphs that merely start like boilerplate are never dropped; headings are never touched")
    func conservative() {
        let long = "© 2027 Copyright held by the owner/author(s). " + Array(repeating: "word", count: 130).joined(separator: " ")
        #expect(kept([para(0, long)]).count == 1)
        let heading = Block(id: "h", kind: .heading(level: 1, number: nil, text: "ACM Reference Format"), role: .body, pageIndex: 0)
        #expect(kept([heading]) == ["H:ACM Reference Format"])
        #expect(kept([para(0, "Permission to make digital or hard copies is discussed in Section 2.", role: .references)]).count == 1)
    }
}

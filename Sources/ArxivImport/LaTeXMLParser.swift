import Foundation
import PaperModel
import SwiftSoup

/// Pure parser that converts arXiv LaTeXML HTML into a `Paper`.
final class LaTeXMLParser {
    private let baseURL: URL
    private let arxivID: String

    private var blocks: [Block] = []
    private var footnotes: [Footnote] = []
    private var seenFootnoteIDs: Set<String> = []
    private var htmlIDToBlockID: [String: String] = [:]
    private var consumedElementObjectIDs: Set<ObjectIdentifier> = []

    private static let furnitureSelectors: [String] = [
        "nav", "header", "footer", "script", "style", "noscript",
        ".ltx_page_header", ".ltx_page_footer", ".ltx_page_navbar", ".ltx_page_logo",
        ".ltx_TOC", ".infobox", ".arxiv-html-footer", ".ds-site-header", ".ds-site-footer",
        ".modal-header", ".modal-footer",
        ".ltx_ERROR", ".ltx_dates", ".ltx_keywords", ".ltx_classification",
        ".ltx_pubnotes", ".ltx_author_notes", ".ltx_listing_data",
        ".ltx_note_frontmatter", ".ltx_role_thanks", ".ltx_role_cc-license",
        ".ltx_thanks_correspondence", ".ltx_role_author_note", ".ltx_role_footnotetext"
    ]

    init(baseURL: URL, arxivID: String) {
        self.baseURL = baseURL
        self.arxivID = arxivID
    }

    static func parse(html: String, baseURL: URL, arxivID: String) throws -> Paper {
        let doc = try SwiftSoup.parse(html, baseURL.absoluteString)
        let effectiveBase = resolveBaseURL(in: doc, fallback: baseURL)
        let parser = LaTeXMLParser(baseURL: effectiveBase, arxivID: arxivID)
        return try parser.parseDocument(doc)
    }

    private static func resolveBaseURL(in doc: Document, fallback: URL) -> URL {
        if let baseHref = try? doc.select("head base[href]").first()?.attr("href"),
           !baseHref.isEmpty,
           let resolved = URL(string: baseHref, relativeTo: fallback)?.absoluteURL {
            return resolved
        }
        return fallback
    }

    private func parseDocument(_ doc: Document) throws -> Paper {
        for selector in Self.furnitureSelectors {
            if let matches = try? doc.select(selector) {
                for el in matches.array() {
                    try? el.remove()
                }
            }
        }

        guard let docRoot = (try doc.select("article.ltx_document").first()) ?? doc.body() else {
            throw ImportError.parse("Missing HTML document root")
        }

        let title = try extractTitle(from: docRoot, doc: doc)
        let authors = try extractAuthors(from: docRoot)

        let titleElement = try docRoot.select(".ltx_title_document").first()
        var passedTitle = (titleElement == nil)

        for child in docRoot.children().array() {
            if !passedTitle {
                if let titleEl = titleElement,
                   child == titleEl || (try? child.select(".ltx_title_document").first() == titleEl) == true {
                    passedTitle = true
                }
                continue
            }
            if child.hasClass("ltx_authors") || child.hasClass("ltx_logical-block") {
                continue
            }
            try processNode(child, role: .body)
        }

        resolveCrossReferences()

        var paper = Paper(
            title: title,
            authors: authors,
            arxivID: arxivID,
            source: .arxivHTML,
            blocks: blocks,
            footnotes: footnotes
        )
        paper.documentDate = PaperDate.fromArxivID(arxivID)
        return paper
    }

    // MARK: - Title & Authors

    private func extractTitle(from docRoot: Element, doc: Document) throws -> String {
        if let titleEl = try docRoot.select(".ltx_title_document").first() {
            let text = normalizeDisplayText(parseInlines(from: titleEl).displayText)
            if !text.isEmpty {
                return text
            }
        }
        let headTitle = normalizeDisplayText(try doc.title())
        if !headTitle.isEmpty {
            return headTitle
        }
        throw ImportError.parse("Could not find document title")
    }

    private func extractAuthors(from docRoot: Element) throws -> [String] {
        let personElements = try docRoot.select(".ltx_authors .ltx_personname").array()
        var authors: [String] = []
        for person in personElements {
            guard let clone = person.copy() as? Element else { continue }
            for supSelector in ["sup", ".ltx_sup", "math", ".ltx_note", "a[href^=mailto:]"] {
                if let removable = try? clone.select(supSelector) {
                    for el in removable.array() { try? el.remove() }
                }
            }
            if let brs = try? clone.select("br") {
                for br in brs.array() {
                    try? br.replaceWith(TextNode(",", nil))
                }
            }
            let raw = normalizeDisplayText(try clone.text())
            let parts = splitAuthorNames(raw)
            for part in parts where !part.isEmpty && !part.contains("@") && !authors.contains(part) {
                authors.append(part)
            }
        }
        return authors
    }

    private func splitAuthorNames(_ raw: String) -> [String] {
        let normalized = raw
            .replacingOccurrences(of: #"\s*,\s*(?:and\s+)?"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"^\s*and\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+and\s+"#, with: "\n", options: .regularExpression)
        return normalized
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ",;"))) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Block Traversal

    private func nextBlockID() -> String {
        "b\(blocks.count)"
    }

    private func appendBlock(_ kind: BlockKind, role: BlockRole, sourceElement: Element? = nil) -> String {
        let id = nextBlockID()
        blocks.append(Block(id: id, kind: kind, role: role))
        if let el = sourceElement {
            registerIDs(under: el, to: id)
        }
        return id
    }

    private func registerID(_ htmlID: String?, to blockID: String, overwrite: Bool = false) {
        guard let htmlID, !htmlID.isEmpty else { return }
        if overwrite || htmlIDToBlockID[htmlID] == nil {
            htmlIDToBlockID[htmlID] = blockID
        }
    }

    private func registerIDs(under element: Element, to blockID: String) {
        registerID(element.id(), to: blockID, overwrite: true)
        if let descendants = try? element.select("[id]") {
            for desc in descendants.array() {
                registerID(desc.id(), to: blockID, overwrite: false)
            }
        }
    }

    private func processNode(_ element: Element, role: BlockRole) throws {
        if consumedElementObjectIDs.contains(ObjectIdentifier(element)) {
            return
        }

        let tag = element.tagName().lowercased()

        if element.hasClass("ltx_abstract") {
            try processAbstractOrAck(element, role: .abstract, defaultTitle: "Abstract")
            return
        }
        if element.hasClass("ltx_acknowledgements") {
            try processAbstractOrAck(element, role: .acknowledgements, defaultTitle: "Acknowledgements")
            return
        }
        if tag == "section" {
            try processSection(element, inheritedRole: role)
            return
        }
        if element.hasClass("ltx_biblist") || tag == "ul" && element.hasClass("ltx_biblist") {
            try processBibList(element)
            return
        }
        if isCodeListing(element) {
            try processCodeListing(element, role: role)
            return
        }
        if isEquationElement(element) {
            try processEquation(element, role: role)
            return
        }
        if isTableContainer(element) {
            try processTableContainer(element, role: role)
            return
        }
        if tag == "table" && element.hasClass("ltx_tabular") {
            try processStandaloneTabular(element, role: role)
            return
        }
        if tag == "figure" && element.hasClass("ltx_figure") {
            if element.hasClass("ltx_figure_panel") { return }
            try processFigure(element, role: role)
            return
        }
        if tag == "ul" || tag == "ol" || tag == "dl" {
            try processList(element, role: role)
            return
        }
        if tag == "p" || element.hasClass("ltx_p") {
            try processParagraphElement(element, role: role)
            return
        }
        if element.hasClass("ltx_para") {
            try processParaContainer(element, role: role)
            return
        }
        if element.hasClass("ltx_inline-block") {
            try processInlineBlock(element, role: role)
            return
        }
        if tag == "h1" || tag == "h2" || tag == "h3" || tag == "h4" || tag == "h5" || tag == "h6" {
            let (number, text) = extractHeadingParts(from: element)
            if !text.isEmpty {
                let level = headingLevel(forTag: tag)
                _ = appendBlock(.heading(level: level, number: number, text: text), role: role, sourceElement: element)
            }
            return
        }

        // Generic container fallback (div, etc.)
        for child in element.children().array() {
            try processNode(child, role: role)
        }
    }

    private func processAbstractOrAck(_ element: Element, role: BlockRole, defaultTitle: String) throws {
        var titleEmitted = false
        var inlineBuffer: [Node] = []

        func flushInlineBuffer() {
            let inlines = parseInlineNodes(inlineBuffer)
            inlineBuffer.removeAll()
            guard !inlines.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let id = appendBlock(.paragraph(inlines), role: role)
            registerID(element.id(), to: id, overwrite: false)
        }

        for node in element.getChildNodes() {
            if let el = node as? Element {
                let tag = el.tagName().lowercased()
                if el.hasClass("ltx_title") || tag == "h1" || tag == "h2" || tag == "h3" || tag == "h4" || tag == "h5" || tag == "h6" {
                    flushInlineBuffer()
                    let (number, text) = extractHeadingParts(from: el)
                    let headingText = text.isEmpty ? defaultTitle : text
                    let bid = appendBlock(.heading(level: 1, number: number, text: headingText), role: role, sourceElement: el)
                    registerID(element.id(), to: bid, overwrite: true)
                    titleEmitted = true
                } else if isBlockLevelElement(el) {
                    flushInlineBuffer()
                    if !titleEmitted {
                        let bid = appendBlock(.heading(level: 1, number: nil, text: defaultTitle), role: role)
                        registerID(element.id(), to: bid, overwrite: true)
                        titleEmitted = true
                    }
                    try processNode(el, role: role)
                } else {
                    inlineBuffer.append(el)
                }
            } else {
                inlineBuffer.append(node)
            }
        }
        if !inlineBuffer.isEmpty && !titleEmitted {
            let bid = appendBlock(.heading(level: 1, number: nil, text: defaultTitle), role: role)
            registerID(element.id(), to: bid, overwrite: true)
        }
        flushInlineBuffer()
    }

    private func processSection(_ section: Element, inheritedRole: BlockRole) throws {
        var role = roleForSection(section, inherited: inheritedRole)
        let titleEl = section.children().array().first {
            let t = $0.tagName().lowercased()
            return t == "h1" || t == "h2" || t == "h3" || t == "h4" || t == "h5" || t == "h6" || $0.hasClass("ltx_title")
        }

        if let titleEl {
            let (number, text) = extractHeadingParts(from: titleEl)
            if role == .body {
                let normalized = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".: "))
                if normalized == "acknowledgements" || normalized == "acknowledgments" {
                    role = .acknowledgements
                } else if normalized == "references" || normalized == "bibliography" {
                    role = .references
                } else if normalized == "appendix" || normalized.hasPrefix("appendix ") {
                    role = .appendix
                }
            }
            if !text.isEmpty {
                let level = headingLevel(forSection: section, titleTag: titleEl.tagName().lowercased())
                let bid = appendBlock(.heading(level: level, number: number, text: text), role: role, sourceElement: titleEl)
                registerID(section.id(), to: bid, overwrite: true)
            }
        }

        for child in section.children().array() {
            if child == titleEl { continue }
            try processNode(child, role: role)
        }
    }

    private func roleForSection(_ section: Element, inherited: BlockRole) -> BlockRole {
        if section.hasClass("ltx_bibliography") { return .references }
        if section.hasClass("ltx_appendix") { return .appendix }
        if section.hasClass("ltx_acknowledgements") { return .acknowledgements }
        if section.hasClass("ltx_abstract") { return .abstract }
        return inherited
    }

    private func headingLevel(forSection section: Element, titleTag: String) -> Int {
        if section.hasClass("ltx_section") || section.hasClass("ltx_appendix") ||
           section.hasClass("ltx_bibliography") || section.hasClass("ltx_acknowledgements") {
            return 1
        }
        if section.hasClass("ltx_subsection") { return 2 }
        if section.hasClass("ltx_subsubsection") || section.hasClass("ltx_paragraph") || section.hasClass("ltx_subparagraph") {
            return 3
        }
        return headingLevel(forTag: titleTag)
    }

    private func headingLevel(forTag tag: String) -> Int {
        switch tag {
        case "h1", "h2": return 1
        case "h3": return 2
        default: return 3
        }
    }

    private func extractHeadingParts(from element: Element) -> (number: String?, text: String) {
        guard let clone = element.copy() as? Element else {
            return (nil, normalizeDisplayText((try? element.text()) ?? ""))
        }
        var number: String?
        if let tagEl = (try? clone.select("> .ltx_tag").first()) ?? (try? clone.select(".ltx_tag").first()) {
            let numText = normalizeDisplayText((try? tagEl.text()) ?? "")
            if !numText.isEmpty {
                number = numText
            }
            try? tagEl.remove()
        }
        let text = normalizeDisplayText(parseInlines(from: clone).displayText)
        return (number, text)
    }

    private func processParaContainer(_ para: Element, role: BlockRole) throws {
        var firstBlockID: String?
        for child in para.children().array() {
            let beforeCount = blocks.count
            try processNode(child, role: role)
            if firstBlockID == nil, blocks.count > beforeCount {
                firstBlockID = blocks[beforeCount].id
            }
        }
        if let firstBlockID {
            registerID(para.id(), to: firstBlockID, overwrite: false)
        }
    }

    private func processInlineBlock(_ element: Element, role: BlockRole) throws {
        // Callout boxes (tcolorbox) are rendered as <span class="ltx_inline-block"><svg>...<foreignObject>...<span class="ltx_p">
        if let fo = (try? element.select("foreignObject, foreignobject").first()) {
            let pNodes = (try? fo.select(".ltx_p, p").array()) ?? []
            if !pNodes.isEmpty {
                for p in pNodes {
                    try processParagraphElement(p, role: role)
                }
                return
            }
            let inlines = parseInlines(from: fo)
            if !inlines.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                _ = appendBlock(.paragraph(inlines), role: role, sourceElement: element)
            }
            return
        }
        for child in element.children().array() {
            try processNode(child, role: role)
        }
    }

    private func processParagraphElement(_ p: Element, role: BlockRole) throws {
        let inlines = parseInlines(from: p)
        guard !inlines.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        _ = appendBlock(.paragraph(inlines), role: role, sourceElement: p)
    }

    // MARK: - Lists

    private func processList(_ listElement: Element, role: BlockRole) throws {
        let tag = listElement.tagName().lowercased()
        let ordered = (tag == "ol")
        var items: [[Inline]] = []

        if tag == "dl" {
            var currentTerm: [Inline]?
            for child in listElement.children().array() {
                let ctag = child.tagName().lowercased()
                if ctag == "dt" {
                    currentTerm = parseInlines(from: child, defaultStyle: .bold)
                } else if ctag == "dd" {
                    let defInlines = parseInlines(from: child)
                    if let term = currentTerm, !term.isEmpty {
                        var combined = term
                        combined.append(.text(": ", style: []))
                        combined.append(contentsOf: defInlines)
                        items.append(coalesceInlines(combined))
                        currentTerm = nil
                    } else if !defInlines.isEmpty {
                        items.append(defInlines)
                    }
                }
            }
        } else {
            for li in listElement.children().array() where li.tagName().lowercased() == "li" {
                let itemInlines = parseListItem(li)
                if !itemInlines.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    items.append(itemInlines)
                }
            }
        }

        guard !items.isEmpty else { return }
        _ = appendBlock(.list(ordered: ordered, items: items), role: role, sourceElement: listElement)
    }

    private static let genericListBullets: Set<String> = [
        "•", "·", "∙", "◦", "▪", "‣", "●", "○", "■", "□", "⁃", "∗", "-", "–", "—",
    ]

    private func parseListItem(_ li: Element) -> [Inline] {
        guard let clone = li.copy() as? Element else { return [] }
        // Match direct children directly: SwiftSoup's `>` selector fails on detached copied elements.
        if let tagSpan = clone.children().array().first(where: { $0.hasClass("ltx_tag_item") || $0.hasClass("ltx_tag") }) {
            let tagText = normalizeDisplayText((try? tagSpan.text()) ?? "")
            // Strip generic bullets when the list renderer draws its own marker.
            if tagText.isEmpty || Self.genericListBullets.contains(tagText) {
                try? tagSpan.remove()
            } else {
                _ = try? tagSpan.after(TextNode(" ", nil))
            }
        }

        var parts: [Inline] = []
        for child in clone.getChildNodes() {
            if let el = child as? Element, el.tagName().lowercased() == "ul" || el.tagName().lowercased() == "ol" {
                for subLi in el.children().array() where subLi.tagName().lowercased() == "li" {
                    let sub = parseListItem(subLi)
                    if !sub.isEmpty {
                        if !parts.isEmpty { parts.append(.text(" ", style: [])) }
                        parts.append(contentsOf: sub)
                    }
                }
            } else {
                let sub = parseInlineNode(child, style: [])
                if !sub.isEmpty {
                    if !parts.isEmpty, let el = child as? Element, el.hasClass("ltx_para") || el.tagName().lowercased() == "p" {
                        parts.append(.text(" ", style: []))
                    }
                    parts.append(contentsOf: sub)
                }
            }
        }
        return coalesceInlines(parts)
    }

    // MARK: - Bibliography

    private func processBibList(_ bibList: Element) throws {
        for li in bibList.children().array() where li.tagName().lowercased() == "li" {
            guard let clone = li.copy() as? Element else { continue }
            var label: String?
            if let tagEl = try? clone.select("> .ltx_tag").first() {
                let raw = normalizeDisplayText((try? tagEl.text()) ?? "")
                if !raw.isEmpty { label = raw }
                try? tagEl.remove()
            }
            let bibBlocks = try clone.select("> .ltx_bibblock").array()
            let content: [Inline]
            if !bibBlocks.isEmpty {
                var merged: [Inline] = []
                for (idx, bb) in bibBlocks.enumerated() {
                    if idx > 0 { merged.append(.text(" ", style: [])) }
                    merged.append(contentsOf: parseInlines(from: bb))
                }
                content = coalesceInlines(merged)
            } else {
                content = parseInlines(from: clone)
            }
            guard !content.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            _ = appendBlock(.reference(label: label, content: content), role: .references, sourceElement: li)
        }
    }

    // MARK: - Equations

    private func isEquationElement(_ element: Element) -> Bool {
        element.hasClass("ltx_equation") || element.hasClass("ltx_equationgroup") || element.hasClass("ltx_eqn_table")
    }

    private func processEquation(_ element: Element, role: BlockRole) throws {
        if element.hasClass("ltx_equationgroup") {
            let eqnRows = try element.select("tr.ltx_equation").array()
            if !eqnRows.isEmpty {
                let groupNumber = extractEquationNumber(from: element)
                var firstID: String?
                for row in eqnRows {
                    let rowNumber = extractEquationNumber(from: row) ?? groupNumber
                    if let eq = buildEquation(from: row, number: rowNumber) {
                        let bid = appendBlock(.equation(eq), role: role, sourceElement: row)
                        if firstID == nil { firstID = bid }
                    }
                }
                if let firstID {
                    registerID(element.id(), to: firstID, overwrite: false)
                }
                return
            }
        }

        let number = extractEquationNumber(from: element)
        if let eq = buildEquation(from: element, number: number) {
            _ = appendBlock(.equation(eq), role: role, sourceElement: element)
        }
    }

    private func extractEquationNumber(from element: Element) -> String? {
        guard let tagEl = try? element.select(".ltx_tag_equation").first() else { return nil }
        let raw = normalizeDisplayText((try? tagEl.text()) ?? "")
        return raw.isEmpty ? nil : raw
    }

    private func buildEquation(from element: Element, number: String?) -> Equation? {
        let mathElements = (try? element.select("math").array()) ?? []
        if !mathElements.isEmpty {
            var latexParts: [String] = []
            var fallbackParts: [String] = []
            for math in mathElements {
                let converted = MathMLConverter.convert(math)
                if let tex = converted.latex, !tex.isEmpty {
                    latexParts.append(tex)
                }
                if !converted.fallbackText.isEmpty {
                    fallbackParts.append(converted.fallbackText)
                }
            }
            let latex = latexParts.isEmpty ? nil : latexParts.joined(separator: " ")
            let rawText = fallbackParts.isEmpty ? nil : fallbackParts.joined(separator: " ")
            return Equation(latex: latex, number: number, imagePath: nil, rawText: rawText)
        }

        if let img = try? element.select("img").first(),
           let src = try? img.attr("src"),
           let resolved = resolveMediaURL(src) {
            return Equation(latex: nil, number: number, imagePath: resolved, rawText: nil)
        }

        return nil
    }

    // MARK: - Code Listings & Algorithms

    private func isCodeListing(_ element: Element) -> Bool {
        element.hasClass("ltx_lstlisting") || element.hasClass("ltx_listing") || element.hasClass("ltx_algorithm")
    }

    private func processCodeListing(_ element: Element, role: BlockRole) throws {
        var caption: [Inline]?
        if let capEl = try element.select("figcaption.ltx_caption").first() {
            let capInlines = parseInlines(from: capEl)
            if !capInlines.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                caption = capInlines
            }
        }

        let lines = try element.select(".ltx_listingline").array()
        let codeText: String
        if !lines.isEmpty {
            codeText = lines.compactMap { line -> String? in
                guard let clone = line.copy() as? Element else { return nil }
                if let tags = try? clone.select(".ltx_tag, .ltx_tag_listingline") {
                    for t in tags.array() { try? t.remove() }
                }
                let raw = (try? clone.text()) ?? ""
                return raw.trimmingCharacters(in: .newlines)
            }.joined(separator: "\n")
        } else if let pre = try element.select("pre, code").first() {
            codeText = (try? pre.text()) ?? ""
        } else {
            guard let clone = element.copy() as? Element else { return }
            if let cap = try? clone.select("figcaption") {
                for c in cap.array() { try? c.remove() }
            }
            codeText = (try? clone.text()) ?? ""
        }

        let trimmed = codeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = appendBlock(.code(caption: caption, text: trimmed), role: role, sourceElement: element)
    }

    // MARK: - Tables

    private func isTableContainer(_ element: Element) -> Bool {
        let tag = element.tagName().lowercased()
        if tag == "figure" && element.hasClass("ltx_table") { return true }
        if tag == "div" && element.hasClass("ltx_table") { return true }
        return false
    }

    private func processTableContainer(_ container: Element, role: BlockRole) throws {
        let captionEl = try container.select("figcaption.ltx_caption").first()
        let (label, caption) = parseCaption(captionEl, tagClass: "ltx_tag_table")

        let tabulars = try topLevelTabulars(in: container)
        let notes = try extractTableNotes(in: container, excludingTabulars: tabulars, captionEl: captionEl)

        if let tabular = tabulars.first {
            consumedElementObjectIDs.insert(ObjectIdentifier(tabular))
            let (rows, headerCount) = try parseTabular(tabular)
            guard !rows.isEmpty else { return }
            let table = Table(label: label, caption: caption, rows: rows, headerRowCount: headerCount, notes: notes, imagePath: nil)
            _ = appendBlock(.table(table), role: role, sourceElement: container)
            return
        }

        let media = extractMediaURLs(in: container)
        if let firstMedia = media.first {
            let table = Table(label: label, caption: caption, rows: [], headerRowCount: 0, notes: notes, imagePath: firstMedia)
            _ = appendBlock(.table(table), role: role, sourceElement: container)
        }
    }

    private func processStandaloneTabular(_ tabular: Element, role: BlockRole) throws {
        consumedElementObjectIDs.insert(ObjectIdentifier(tabular))
        let (rows, headerCount) = try parseTabular(tabular)
        guard !rows.isEmpty else { return }
        let table = Table(label: nil, caption: [], rows: rows, headerRowCount: headerCount, notes: [], imagePath: nil)
        _ = appendBlock(.table(table), role: role, sourceElement: tabular)
    }

    private func topLevelTabulars(in container: Element) throws -> [Element] {
        let all = try container.select("table.ltx_tabular").array()
        return all.filter { table in
            var cur = table.parent()
            while let p = cur, p != container {
                if p.tagName().lowercased() == "table" && p.hasClass("ltx_tabular") {
                    return false
                }
                cur = p.parent()
            }
            return true
        }
    }

    private func parseTabular(_ tabular: Element) throws -> (rows: [[TableCell]], headerRowCount: Int) {
        var theadRows: [Element] = []
        var bodyRows: [Element] = []

        for child in tabular.children().array() {
            let ctag = child.tagName().lowercased()
            if ctag == "thead" {
                theadRows.append(contentsOf: child.children().array().filter { $0.tagName().lowercased() == "tr" })
            } else if ctag == "tbody" || ctag == "tfoot" {
                bodyRows.append(contentsOf: child.children().array().filter { $0.tagName().lowercased() == "tr" })
            } else if ctag == "tr" {
                bodyRows.append(child)
            }
        }

        let allRowElements = theadRows + bodyRows
        guard !allRowElements.isEmpty else { return ([], 0) }

        var parsedRows: [[TableCell]] = allRowElements.map { tr in
            let cellElements = tr.children().array().filter {
                let t = $0.tagName().lowercased()
                return t == "td" || t == "th"
            }
            return cellElements.map { td in
                let colSpan = max(1, Int((try? td.attr("colspan")) ?? "") ?? 1)
                let rowSpan = max(1, Int((try? td.attr("rowspan")) ?? "") ?? 1)
                let isTh = td.tagName().lowercased() == "th" || td.hasClass("ltx_th")
                let inlines = parseTableCellInlines(td)
                return TableCell(content: inlines, isHeader: isTh, colSpan: colSpan, rowSpan: rowSpan)
            }
        }

        let headerCount = detectHeaderRowCount(allRowElements: allRowElements, theadCount: theadRows.count, parsedRows: parsedRows)
        if headerCount > 0 {
            for r in 0..<min(headerCount, parsedRows.count) {
                for c in 0..<parsedRows[r].count {
                    parsedRows[r][c].isHeader = true
                }
            }
        }

        return (parsedRows, headerCount)
    }

    private func detectHeaderRowCount(allRowElements: [Element], theadCount: Int, parsedRows: [[TableCell]]) -> Int {
        if theadCount > 0 {
            return theadCount
        }
        var thLeading = 0
        for row in parsedRows {
            if !row.isEmpty && row.allSatisfy({ $0.isHeader }) {
                thLeading += 1
            } else {
                break
            }
        }
        if thLeading > 0 {
            return thLeading
        }

        // Booktabs heuristic: row 0 has ltx_border_tt, and the first body row has ltx_border_t.
        let row0Cells = directCellElements(in: allRowElements[0])
        let row0HasTopRule = row0Cells.contains { $0.hasClass("ltx_border_tt") || $0.hasClass("ltx_border_t") }
        if row0HasTopRule && allRowElements.count >= 2 {
            for idx in 1..<min(allRowElements.count, 5) {
                let cells = directCellElements(in: allRowElements[idx])
                if cells.contains(where: { $0.hasClass("ltx_border_t") }) {
                    return idx
                }
            }
            if row0Cells.contains(where: { $0.hasClass("ltx_border_b") || $0.hasClass("ltx_border_bb") }) {
                return 1
            }
        }

        return 0
    }

    private func directCellElements(in tr: Element) -> [Element] {
        tr.children().array().filter {
            let t = $0.tagName().lowercased()
            return t == "td" || t == "th"
        }
    }

    private func parseTableCellInlines(_ cell: Element) -> [Inline] {
        // Handle nested ltx_tabular (e.g. makecell) cleanly without dropping spaces between lines.
        if let nestedTables = try? cell.select("table.ltx_tabular"), !nestedTables.isEmpty() {
            var parts: [Inline] = []
            for child in cell.getChildNodes() {
                if let el = child as? Element, el.tagName().lowercased() == "table" && el.hasClass("ltx_tabular") {
                    let nested = flattenNestedTabular(el)
                    if !nested.isEmpty {
                        if !parts.isEmpty { parts.append(.text(" ", style: [])) }
                        parts.append(contentsOf: nested)
                    }
                } else {
                    parts.append(contentsOf: parseInlineNode(child, style: []))
                }
            }
            return coalesceInlines(parts)
        }
        return parseInlines(from: cell)
    }

    private func flattenNestedTabular(_ table: Element) -> [Inline] {
        let trs = (try? table.select("tr").array()) ?? []
        var parts: [Inline] = []
        for (rIdx, tr) in trs.enumerated() {
            if rIdx > 0 && !parts.isEmpty {
                parts.append(.text(" ", style: []))
            }
            let cells = directCellElements(in: tr)
            for (cIdx, td) in cells.enumerated() {
                if cIdx > 0 && !parts.isEmpty {
                    parts.append(.text(" ", style: []))
                }
                parts.append(contentsOf: parseInlines(from: td))
            }
        }
        return coalesceInlines(parts)
    }

    private func extractTableNotes(in container: Element, excludingTabulars: [Element], captionEl: Element?) throws -> [[Inline]] {
        let excludedSet = Set(excludingTabulars.map { ObjectIdentifier($0) })
        var notes: [[Inline]] = []

        func isInsideExcluded(_ el: Element) -> Bool {
            var cur: Element? = el
            while let p = cur {
                if excludedSet.contains(ObjectIdentifier(p)) { return true }
                if let cap = captionEl, p == cap { return true }
                if p == container { break }
                cur = p.parent()
            }
            return false
        }

        let itemElements = try container.select("li.ltx_item").array().filter { !isInsideExcluded($0) }
        if !itemElements.isEmpty {
            for li in itemElements {
                let inlines = parseListItem(li)
                if !inlines.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    notes.append(inlines)
                }
            }
            return notes
        }

        let paraNotes = try container.select(".ltx_note, p.ltx_p").array().filter { !isInsideExcluded($0) }
        for p in paraNotes {
            let inlines = parseInlines(from: p)
            if !inlines.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                notes.append(inlines)
            }
        }
        return notes
    }

    // MARK: - Figures

    private func processFigure(_ figure: Element, role: BlockRole) throws {
        // Check if this figure.ltx_figure also embeds paired figure.ltx_table + table.ltx_tabular (e.g. A1.F8 + A1.T8).
        let embeddedTables = try figure.select("figure.ltx_table").array()
        let tabulars = try topLevelTabulars(in: figure)
        for et in embeddedTables { consumedElementObjectIDs.insert(ObjectIdentifier(et)) }
        for tab in tabulars { consumedElementObjectIDs.insert(ObjectIdentifier(tab)) }

        let mainCaptionEl = try figure.select("figcaption.ltx_caption").array().first { cap in
            closestFigure(of: cap) == figure
        }
        let (figLabel, figCaption) = parseCaption(mainCaptionEl, tagClass: "ltx_tag_figure")

        // Collect media outside tabulars / embedded ltx_table cells.
        let imageURLs = extractMediaURLs(in: figure, excludingContainers: tabulars + embeddedTables)

        if !imageURLs.isEmpty || !figCaption.isEmpty || figLabel != nil {
            let fig = Figure(label: figLabel, caption: figCaption, imagePaths: imageURLs)
            _ = appendBlock(.figure(fig), role: role, sourceElement: figure)
        }

        // Emit any paired embedded table(s) inside this figure container.
        for (idx, tabular) in tabulars.enumerated() {
            let pairedMeta = idx < embeddedTables.count ? embeddedTables[idx] : nil
            let pairedCapEl = try pairedMeta?.select("figcaption.ltx_caption").first()
            let (tLabel, tCaption) = parseCaption(pairedCapEl, tagClass: "ltx_tag_table")
            let (rows, headerCount) = try parseTabular(tabular)
            guard !rows.isEmpty else { continue }
            let table = Table(label: tLabel, caption: tCaption, rows: rows, headerRowCount: headerCount, notes: [], imagePath: nil)
            let bid = appendBlock(.table(table), role: role, sourceElement: tabular)
            if let pairedMeta {
                registerIDs(under: pairedMeta, to: bid)
            }
        }
    }

    private func closestFigure(of element: Element) -> Element? {
        var cur = element.parent()
        while let p = cur {
            if p.tagName().lowercased() == "figure" { return p }
            cur = p.parent()
        }
        return nil
    }

    private func parseCaption(_ captionEl: Element?, tagClass: String) -> (label: String?, caption: [Inline]) {
        guard let captionEl, let clone = captionEl.copy() as? Element else {
            return (nil, [])
        }
        var label: String?
        if let tagEl = (try? clone.select(".\(tagClass)").first()) ?? (try? clone.select(".ltx_tag").first()) {
            let raw = normalizeDisplayText((try? tagEl.text()) ?? "")
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ":.")))
            if !raw.isEmpty {
                label = raw
            }
            try? tagEl.remove()
        }
        let inlines = parseInlines(from: clone)
        return (label, inlines)
    }

    private func extractMediaURLs(in container: Element, excludingContainers: [Element] = []) -> [String] {
        let excludedIDs = Set(excludingContainers.map { ObjectIdentifier($0) })
        func isExcluded(_ el: Element) -> Bool {
            var cur: Element? = el
            while let p = cur {
                if excludedIDs.contains(ObjectIdentifier(p)) { return true }
                if p == container { break }
                cur = p.parent()
            }
            return false
        }

        var urls: [String] = []
        var seen: Set<String> = []

        if let imgs = try? container.select("img").array() {
            for img in imgs where !isExcluded(img) {
                if let src = try? img.attr("src"), let resolved = resolveMediaURL(src), seen.insert(resolved).inserted {
                    urls.append(resolved)
                }
            }
        }
        if let objects = try? container.select("object[data]").array() {
            for obj in objects where !isExcluded(obj) {
                let typeAttr = ((try? obj.attr("type")) ?? "").lowercased()
                let isGraphic = obj.hasClass("ltx_graphics") || typeAttr.hasPrefix("image/")
                if isGraphic, let dataAttr = try? obj.attr("data"), let resolved = resolveMediaURL(dataAttr), seen.insert(resolved).inserted {
                    urls.append(resolved)
                }
            }
        }
        return urls
    }

    private func resolveMediaURL(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("data:") {
            return trimmed
        }
        if let absolute = URL(string: trimmed), absolute.scheme != nil {
            return absolute.absoluteString
        }
        // Avoid duplicating trailing versioned directory when baseURL already ends with e.g. `/2504.04699v2/`.
        var effectiveBase = baseURL
        let lastComponent = baseURL.lastPathComponent
        if !lastComponent.isEmpty && baseURL.path.hasSuffix("/") && trimmed.hasPrefix("\(lastComponent)/") {
            effectiveBase = baseURL.deletingLastPathComponent()
        }
        return URL(string: trimmed, relativeTo: effectiveBase)?.absoluteURL.absoluteString
    }

    // MARK: - Inline Parsing

    private func parseInlines(from element: Element, defaultStyle: InlineStyle = []) -> [Inline] {
        coalesceInlines(parseInlineNodes(element.getChildNodes(), style: defaultStyle))
    }

    private func parseInlineNodes(_ nodes: [Node], style: InlineStyle = []) -> [Inline] {
        var result: [Inline] = []
        for node in nodes {
            result.append(contentsOf: parseInlineNode(node, style: style))
        }
        return coalesceInlines(result)
    }

    private func parseInlineNode(_ node: Node, style: InlineStyle) -> [Inline] {
        if let textNode = node as? TextNode {
            let normalized = normalizeRawTextNode(textNode.getWholeText())
            return normalized.isEmpty ? [] : [.text(normalized, style: style)]
        }
        guard let el = node as? Element else { return [] }
        let tag = el.tagName().lowercased()

        if tag == "br" {
            return [.text("\n", style: style)]
        }
        if tag == "math" {
            let converted = MathMLConverter.convert(el)
            return [.math(latex: converted.latex, fallbackText: converted.fallbackText)]
        }
        if el.hasClass("ltx_note") {
            return [handleInlineFootnote(el)]
        }
        if el.hasClass("ltx_cite") || tag == "cite" {
            return [handleCitation(el)]
        }
        if tag == "a" {
            return handleAnchor(el, style: style)
        }

        let updatedStyle = applyInlineStyle(from: el, tag: tag, base: style)
        var out: [Inline] = []
        for child in el.getChildNodes() {
            out.append(contentsOf: parseInlineNode(child, style: updatedStyle))
        }
        return out
    }

    private func applyInlineStyle(from el: Element, tag: String, base: InlineStyle) -> InlineStyle {
        var s = base
        if tag == "em" || tag == "i" || el.hasClass("ltx_emph") || el.hasClass("ltx_font_italic") {
            s.insert(.italic)
        }
        if tag == "strong" || tag == "b" || el.hasClass("ltx_font_bold") {
            s.insert(.bold)
        }
        if el.hasClass("ltx_font_medium") || el.hasClass("ltx_font_normal") {
            s.remove(.bold)
        }
        if el.hasClass("ltx_font_upright") {
            s.remove(.italic)
        }
        if tag == "code" || tag == "tt" || tag == "kbd" || tag == "samp" ||
           el.hasClass("ltx_verbatim") || el.hasClass("ltx_font_typewriter") {
            s.insert(.monospace)
        }
        if el.hasClass("ltx_font_smallcaps") {
            s.insert(.smallCaps)
        }
        if tag == "sup" || el.hasClass("ltx_sup") {
            s.insert(.superscript)
        }
        if tag == "sub" || el.hasClass("ltx_sub") {
            s.insert(.subscript_)
        }
        return s
    }

    private func handleCitation(_ cite: Element) -> Inline {
        let anchors = (try? cite.select("a[href]").array()) ?? []
        var keys: [String] = []
        for a in anchors {
            if let href = try? a.attr("href"), href.hasPrefix("#") {
                let key = String(href.dropFirst())
                if !key.isEmpty && !keys.contains(key) {
                    keys.append(key)
                }
            }
        }
        // Render citation display text without turning internal <a class="ltx_ref"> into .crossRef.
        let display = normalizeDisplayText(renderCitationDisplay(cite))
        return .citation(display: display, keys: keys)
    }

    private func renderCitationDisplay(_ node: Node) -> String {
        if let tn = node as? TextNode {
            return normalizeRawTextNode(tn.getWholeText())
        }
        guard let el = node as? Element else { return "" }
        if el.tagName().lowercased() == "math" {
            return MathMLConverter.convert(el).fallbackText
        }
        return el.getChildNodes().map { renderCitationDisplay($0) }.joined()
    }

    private func handleAnchor(_ a: Element, style: InlineStyle) -> [Inline] {
        let href = ((try? a.attr("href")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let text = normalizeDisplayText(renderCitationDisplay(a))

        if href.hasPrefix("#") {
            let targetHTMLID = String(href.dropFirst())
            // Store raw HTML ID temporarily; pass 2 replaces it with the mapped Block.id.
            return [.crossRef(display: text, targetBlockID: targetHTMLID)]
        }

        if href.hasPrefix("http://") || href.hasPrefix("https://") || href.hasPrefix("mailto:") {
            let display = text.isEmpty ? href : text
            return [.link(text: display, url: href)]
        }

        if a.hasClass("ltx_ref") && !a.hasClass("ltx_url") && !href.isEmpty {
            return [.crossRef(display: text, targetBlockID: href)]
        }

        return text.isEmpty ? [] : [.text(text, style: style)]
    }

    private func handleInlineFootnote(_ noteEl: Element) -> Inline {
        let markEl = (try? noteEl.select("> .ltx_note_mark, .ltx_note_mark, .ltx_tag_note").first())
        let rawMark = normalizeDisplayText((try? markEl?.text()) ?? "")
        let mark = rawMark.isEmpty ? "\(footnotes.count + 1)" : rawMark

        let rawID = noteEl.id()
        let fnID = rawID.isEmpty ? "fn\(footnotes.count + 1)" : rawID

        if seenFootnoteIDs.insert(fnID).inserted {
            let contentSource = (try? noteEl.select(".ltx_note_content").first()) ?? noteEl
            let contentInlines: [Inline]
            if let clone = contentSource.copy() as? Element {
                for sel in [".ltx_note_mark", ".ltx_tag_note", ".ltx_note_type"] {
                    if let matches = try? clone.select(sel) {
                        for m in matches.array() { try? m.remove() }
                    }
                }
                contentInlines = parseInlines(from: clone)
            } else {
                contentInlines = []
            }
            footnotes.append(Footnote(id: fnID, mark: mark, content: contentInlines))
        }

        return .footnoteRef(footnoteID: fnID, mark: mark)
    }

    // MARK: - Text Normalization & Coalescing

    private func normalizeRawTextNode(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{2061}", with: "")
            .replacingOccurrences(of: "\u{2062}", with: "")
            .replacingOccurrences(of: "\u{2063}", with: "")
            .replacingOccurrences(of: "\u{2064}", with: "")
            .replacingOccurrences(of: "\u{2011}", with: "-")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private func normalizeDisplayText(_ s: String) -> String {
        normalizeRawTextNode(s).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func coalesceInlines(_ input: [Inline]) -> [Inline] {
        var result: [Inline] = []
        for item in input {
            switch item {
            case .text(var str, let style):
                guard !str.isEmpty else { continue }
                if let prev = result.last {
                    if prev.displayText.hasSuffix(" ") && str.hasPrefix(" ") {
                        str = String(str.dropFirst())
                    }
                }
                guard !str.isEmpty else { continue }
                if case .text(let prevStr, let prevStyle)? = result.last, prevStyle == style {
                    result[result.count - 1] = .text(prevStr + str, style: style)
                } else {
                    result.append(.text(str, style: style))
                }
            default:
                result.append(item)
            }
        }

        if case .text(let firstStr, let firstStyle)? = result.first {
            let trimmed = firstStr.replacingOccurrences(of: #"^ +"#, with: "", options: .regularExpression)
            if trimmed.isEmpty {
                result.removeFirst()
            } else {
                result[0] = .text(trimmed, style: firstStyle)
            }
        }
        if case .text(let lastStr, let lastStyle)? = result.last {
            let trimmed = lastStr.replacingOccurrences(of: #" +$"#, with: "", options: .regularExpression)
            if trimmed.isEmpty {
                result.removeLast()
            } else {
                result[result.count - 1] = .text(trimmed, style: lastStyle)
            }
        }

        return result
    }

    private func isBlockLevelElement(_ el: Element) -> Bool {
        let tag = el.tagName().lowercased()
        if ["section", "figure", "table", "ul", "ol", "dl", "p", "h1", "h2", "h3", "h4", "h5", "h6"].contains(tag) {
            return true
        }
        return el.hasClass("ltx_para") || el.hasClass("ltx_p") || el.hasClass("ltx_listing") ||
               el.hasClass("ltx_algorithm") || el.hasClass("ltx_table") || el.hasClass("ltx_equation") ||
               el.hasClass("ltx_equationgroup") || el.hasClass("ltx_inline-block")
    }

    // MARK: - Pass 2: Cross-reference resolution

    private func resolveCrossReferences() {
        for i in blocks.indices {
            switch blocks[i].kind {
            case .paragraph(let inlines):
                blocks[i].kind = .paragraph(resolveInlines(inlines))
            case .list(let ordered, let items):
                blocks[i].kind = .list(ordered: ordered, items: items.map(resolveInlines))
            case .table(var table):
                table.caption = resolveInlines(table.caption)
                table.notes = table.notes.map(resolveInlines)
                table.rows = table.rows.map { row in
                    row.map { cell in
                        var updated = cell
                        updated.content = resolveInlines(cell.content)
                        return updated
                    }
                }
                blocks[i].kind = .table(table)
            case .figure(var figure):
                figure.caption = resolveInlines(figure.caption)
                blocks[i].kind = .figure(figure)
            case .code(let caption, let text):
                blocks[i].kind = .code(caption: caption.map(resolveInlines), text: text)
            case .reference(let label, let content):
                blocks[i].kind = .reference(label: label, content: resolveInlines(content))
            case .heading, .equation:
                break
            }
        }

        for i in footnotes.indices {
            footnotes[i].content = resolveInlines(footnotes[i].content)
        }
    }

    private func resolveInlines(_ inlines: [Inline]) -> [Inline] {
        inlines.map { inline in
            guard case .crossRef(let display, let rawTarget) = inline else {
                return inline
            }
            guard let rawTarget, !rawTarget.isEmpty else {
                return .crossRef(display: display, targetBlockID: nil)
            }
            return .crossRef(display: display, targetBlockID: htmlIDToBlockID[rawTarget])
        }
    }
}

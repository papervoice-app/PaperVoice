import Foundation
import PDFKit
import PaperModel
import Testing
@testable import ArxivImport

@Suite("ArxivImport Tests")
struct ArxivImportTests {
    private static let allFixtureIDs = [
        "2408.07321",
        "2502.06215",
        "2504.04699",
        "2505.10961",
        "2604.17860",
    ]

    // MARK: - Fixture Helpers

    private func loadFixtureHTML(id: String) throws -> String {
        guard let url = Bundle.module.url(forResource: id, withExtension: "html", subdirectory: "Fixtures") else {
            throw FixtureError.missing(id)
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func parseFixture(id: String) throws -> Paper {
        let html = try loadFixtureHTML(id: id)
        let baseURL = URL(string: "https://arxiv.org/html/\(id)")!
        return try ArxivImporter.parse(html: html, baseURL: baseURL, arxivID: id)
    }

    private func blockPlainText(_ block: Block) -> String {
        switch block.kind {
        case .heading(_, let number, let text):
            return [number, text].compactMap { $0 }.joined(separator: " ")
        case .paragraph(let inlines):
            return inlines.displayText
        case .list(_, let items):
            return items.map(\.displayText).joined(separator: "\n")
        case .equation(let eq):
            return [eq.number, eq.latex, eq.rawText].compactMap { $0 }.joined(separator: " ")
        case .table(let table):
            let cells = table.rows.flatMap { $0.map(\.content.displayText) }
            return ([table.label, table.caption.displayText].compactMap { $0 } + cells + table.notes.map(\.displayText))
                .joined(separator: " ")
        case .figure(let fig):
            return [fig.label, fig.caption.displayText].compactMap { $0 }.joined(separator: " ")
        case .code(let caption, let text):
            return [caption?.displayText, text].compactMap { $0 }.joined(separator: "\n")
        case .reference(let label, let content):
            return [label, content.displayText].compactMap { $0 }.joined(separator: " ")
        }
    }

    private func allInlines(in paper: Paper) -> [Inline] {
        var result: [Inline] = []
        for block in paper.blocks {
            switch block.kind {
            case .paragraph(let inlines):
                result.append(contentsOf: inlines)
            case .list(_, let items):
                for item in items { result.append(contentsOf: item) }
            case .table(let table):
                result.append(contentsOf: table.caption)
                for row in table.rows {
                    for cell in row { result.append(contentsOf: cell.content) }
                }
                for note in table.notes { result.append(contentsOf: note) }
            case .figure(let fig):
                result.append(contentsOf: fig.caption)
            case .code(let caption, _):
                if let caption { result.append(contentsOf: caption) }
            case .reference(_, let content):
                result.append(contentsOf: content)
            case .heading, .equation:
                break
            }
        }
        for fn in paper.footnotes {
            result.append(contentsOf: fn.content)
        }
        return result
    }

    /// Computes effective column count per row accounting for `colSpan` and `rowSpan`.
    private func rowColumnCounts(for table: Table) -> [Int] {
        var occupied: Set<GridCoord> = []
        var counts: [Int] = []
        for (rIdx, row) in table.rows.enumerated() {
            var cIdx = 0
            var rowMaxCol = 0
            for cell in row {
                while occupied.contains(GridCoord(row: rIdx, col: cIdx)) {
                    cIdx += 1
                }
                let cs = max(1, cell.colSpan)
                let rs = max(1, cell.rowSpan)
                for dr in 0..<rs {
                    for dc in 0..<cs {
                        occupied.insert(GridCoord(row: rIdx + dr, col: cIdx + dc))
                    }
                }
                rowMaxCol = max(rowMaxCol, cIdx + cs)
                cIdx += cs
            }
            // Account for cells spanning into this row at the right edge
            let spannedMax = occupied.filter { $0.row == rIdx }.map { $0.col + 1 }.max() ?? 0
            counts.append(max(rowMaxCol, spannedMax))
        }
        return counts
    }

    // MARK: - 2504.04699 (R2Vul) Detailed Tests

    @Test("2504.04699 R2Vul title, structure, tables, equations, footnotes, refs, crossRefs")
    func r2vulDetailedParse() throws {
        let paper = try parseFixture(id: "2504.04699")

        #expect(paper.arxivID == "2504.04699")
        #expect(paper.source == .arxivHTML)
        #expect(paper.title == "R2Vul: Learning to Reason about Software Vulnerabilities with Reinforcement Learning and Structured Reasoning Distillation")
        #expect(paper.authors.count == 15)
        #expect(paper.authors.first == "Martin Weyssow")
        #expect(paper.authors.last == "David Lo")

        // Abstract & roles
        #expect(paper.blocks.contains { $0.role == .abstract })
        #expect(paper.blocks.contains { $0.role == .body })
        #expect(paper.blocks.contains { $0.role == .references })
        #expect(paper.blocks.contains { $0.role == .appendix })

        // References
        let referenceBlocks = paper.blocks.filter {
            if case .reference = $0.kind { return $0.role == .references }
            return false
        }
        #expect(referenceBlocks.count == 61)

        // Table 1 verification
        let tables = paper.blocks.compactMap { block -> Table? in
            if case .table(let t) = block.kind { return t }
            return nil
        }
        let table1 = try #require(tables.first { $0.label == "Table 1" })
        #expect(table1.headerRowCount == 1)
        #expect(table1.rows.count == 25)
        let headerTexts = table1.rows[0].map { $0.content.displayText }
        #expect(headerTexts == ["Model", "C#", "JavaScript", "Java", "Python", "C", "Macro-F1"])
        #expect(table1.rows[0].allSatisfy { $0.isHeader })
        #expect(table1.notes.count == 2)

        let r2vul05Row = try #require(table1.rows.first { row in
            row.first?.content.displayText.hasPrefix("Qwen2.5-0.5B / R2Vul") == true
        })
        let r2vul05Texts = r2vul05Row.map { $0.content.displayText }
        #expect(r2vul05Texts.contains("82.80"))

        // Equations (1)–(3)
        let equations = paper.blocks.compactMap { block -> Equation? in
            if case .equation(let eq) = block.kind { return eq }
            return nil
        }
        #expect(equations.count == 4)
        let eq1 = try #require(equations.first { $0.number == "(1)" })
        let eq2 = try #require(equations.first { $0.number == "(2)" })
        let eq3 = try #require(equations.first { $0.number == "(3)" })
        #expect(eq1.latex?.contains("ORPO") == true)
        #expect(eq1.latex?.contains("SFT") == true)
        #expect(eq2.latex?.contains("SFT") == true)
        #expect(eq3.latex?.contains("OR") == true)

        // No arXiv margin stamp in non-reference blocks, and no arXiv:2504.04699 stamp anywhere
        for block in paper.blocks {
            let text = blockPlainText(block)
            #expect(!text.contains("arXiv:2504.04699"))
            if block.role != .references {
                #expect(!text.contains("arXiv:"))
            }
        }

        // Footnotes extracted & referenced inline
        #expect(paper.footnotes.count == 2)
        #expect(paper.footnotes.contains { $0.id == "footnote1" && $0.mark == "1" && $0.content.displayText.contains("Common Weaknesses Enumeration") })
        #expect(paper.footnotes.contains { $0.id == "footnote2" && $0.mark == "2" })
        let footnoteRefs = allInlines(in: paper).compactMap { inline -> String? in
            if case .footnoteRef(let id, _) = inline { return id }
            return nil
        }
        #expect(footnoteRefs.contains("footnote1"))
        #expect(footnoteRefs.contains("footnote2"))

        // Cross-references resolve to valid block IDs
        let validBlockIDs = Set(paper.blocks.map(\.id))
        let crossRefs = allInlines(in: paper).compactMap { inline -> (String, String?)? in
            if case .crossRef(let display, let target) = inline { return (display, target) }
            return nil
        }
        #expect(!crossRefs.isEmpty)
        for (_, target) in crossRefs {
            let resolved = try #require(target)
            #expect(validBlockIDs.contains(resolved))
        }

        // Figure image URLs left absolute by parse(html:baseURL:arxivID:)
        let figures = paper.blocks.compactMap { block -> Figure? in
            if case .figure(let f) = block.kind { return f }
            return nil
        }
        #expect(figures.contains { $0.imagePaths.contains("https://arxiv.org/html/2504.04699v2/orpo_hp_heatmap.png") })
        #expect(figures.contains { $0.imagePaths.contains("https://arxiv.org/html/2504.04699v2/methodology.svg") })
    }

    // MARK: - Generic Checks Across All 5 Fixtures

    @Test("Generic structural invariants across all 5 arXiv fixtures", arguments: allFixtureIDs)
    func genericFixtureChecks(id: String) throws {
        let paper = try parseFixture(id: id)

        #expect(!paper.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(!paper.authors.isEmpty)
        #expect(!paper.blocks.isEmpty)

        // Sequential block IDs "b0", "b1", ...
        for (idx, block) in paper.blocks.enumerated() {
            #expect(block.id == "b\(idx)")
        }

        // No arXiv margin stamp in any block
        for block in paper.blocks {
            let text = blockPlainText(block)
            #expect(!text.contains("arXiv:\(id)"))
        }

        // Table checks:
        // Note: 2604.17860.html is an IEEE Security & Privacy magazine article fixture with 0 tables in HTML.
        let tables = paper.blocks.compactMap { block -> Table? in
            if case .table(let t) = block.kind { return t }
            return nil
        }
        if id != "2604.17860" {
            #expect(tables.count >= 1)
        } else {
            #expect(tables.isEmpty)
        }

        for table in tables {
            #expect(!table.rows.isEmpty)
            let counts = rowColumnCounts(for: table)
            #expect(Set(counts).count == 1, "Inconsistent column counts in \(id) \(table.label ?? "<unlabeled>"): \(counts)")
        }

        // Equation checks: every equation has non-empty latex
        let equations = paper.blocks.compactMap { block -> Equation? in
            if case .equation(let eq) = block.kind { return eq }
            return nil
        }
        for eq in equations {
            let latex = try #require(eq.latex)
            #expect(!latex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @Test("2408.07321 code listings, sub-figures, and lists")
    func vercationSpecifics() throws {
        let paper = try parseFixture(id: "2408.07321")
        let codes = paper.blocks.compactMap { block -> (caption: [Inline]?, text: String)? in
            if case .code(let c, let t) = block.kind { return (c, t) }
            return nil
        }
        #expect(codes.count == 2)
        #expect(!codes[0].text.contains("⬇"))
        #expect(codes[0].text.contains("mxf_read_primer_pack"))

        let figures = paper.blocks.compactMap { block -> Figure? in
            if case .figure(let f) = block.kind { return f }
            return nil
        }
        let ablationFig = try #require(figures.first { $0.imagePaths.count == 3 })
        #expect(ablationFig.imagePaths[0].hasSuffix("ablation_1.png"))
        #expect(ablationFig.caption.displayText.contains("The Vulnerable Statements Extracted by Different Methods"))

        let lists = paper.blocks.filter {
            if case .list = $0.kind { return true }
            return false
        }
        #expect(lists.count >= 4)
    }

    @Test("2505.10961 acknowledgements, table notes, and callout boxes")
    func vultrialSpecifics() throws {
        let paper = try parseFixture(id: "2505.10961")
        #expect(paper.blocks.contains { $0.role == .acknowledgements })

        let tables = paper.blocks.compactMap { block -> Table? in
            if case .table(let t) = block.kind { return t }
            return nil
        }
        let table1 = try #require(tables.first { $0.label == "Table 1" })
        #expect(table1.notes.count >= 2)

        let hasRQ1 = paper.blocks.contains { blockPlainText($0).contains("Answer to RQ1:") }
        #expect(hasRQ1)
    }

    @Test("2604.17860 cleans title pubnotes and LaTeXML error furniture")
    func titancaSpecifics() throws {
        let paper = try parseFixture(id: "2604.17860")
        #expect(paper.title == "TitanCA: Lessons from Orchestrating LLM Agents to Discover 100+ CVEs")
        for block in paper.blocks {
            let text = blockPlainText(block)
            #expect(!text.contains("\\jvol"))
            #expect(!text.contains("\\sptitle"))
            #expect(!text.contains("\\chapterinitial"))
            #expect(!text.contains("{IEEEbiography}"))
        }
    }

    // MARK: - Network Import & Asset Localization (Mocked URLProtocol)

    @Suite("Mocked Network Import", .serialized)
    struct MockedNetworkTests {
        @Test("importPaper downloads figure images and rewrites paths to relative img/")
        func importPaperDownloadsAssets() async throws {
            guard let url = Bundle.module.url(forResource: "2504.04699", withExtension: "html", subdirectory: "Fixtures") else {
                throw FixtureError.missing("2504.04699")
            }
            let fixtureHTML = try String(contentsOf: url, encoding: .utf8)
            let htmlData = Data(fixtureHTML.utf8)
            let pngStub = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            let svgStub = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>".utf8)

            MockURLProtocol.setHandler { request in
                guard let url = request.url else { throw URLError(.badURL) }
                if url.absoluteString == "https://arxiv.org/html/2504.04699" {
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
                    return (response, htmlData)
                }
                if url.pathExtension == "png" {
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
                    return (response, pngStub)
                }
                if url.pathExtension == "svg" {
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/svg+xml"])!
                    return (response, svgStub)
                }
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            defer { MockURLProtocol.setHandler(nil) }

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockURLProtocol.self]
            let importer = ArxivImporter(session: URLSession(configuration: config))

            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ArxivImportAssetTest-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let paper = try await importer.importPaper(arxivID: "2504.04699v2", assetsDir: tempDir)
            #expect(paper.arxivID == "2504.04699")

            let figures = paper.blocks.compactMap { block -> Figure? in
                if case .figure(let f) = block.kind { return f }
                return nil
            }
            let heatmapFig = try #require(figures.first { $0.imagePaths.contains { $0.hasSuffix("orpo_hp_heatmap.png") } })
            let relPath = try #require(heatmapFig.imagePaths.first)
            #expect(relPath == "img/orpo_hp_heatmap.png")
            let diskURL = tempDir.appendingPathComponent(relPath)
            #expect(FileManager.default.fileExists(atPath: diskURL.path))
        }

        @Test("importPaper throws htmlUnavailable on 404")
        func importPaper404() async throws {
            MockURLProtocol.setHandler { request in
                let url = request.url!
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (response, Data("Not Found".utf8))
            }
            defer { MockURLProtocol.setHandler(nil) }

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockURLProtocol.self]
            let importer = ArxivImporter(session: URLSession(configuration: config))
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ArxivImport404-\(UUID().uuidString)", isDirectory: true)

            await #expect(throws: ImportError.self) {
                _ = try await importer.importPaper(arxivID: "9999.99999", assetsDir: tempDir)
            }
        }
    }

    @Test("importPaper(pdfURL:) throws notArxiv when PDF lacks arXiv ID")
    func importNonArxivPDF() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("NonArxiv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pdfURL = tempDir.appendingPathComponent("notes.pdf")
        try makePDF(at: pdfURL, text: "Just some lecture notes without an identifier.", subject: nil)

        let importer = ArxivImporter()
        do {
            _ = try await importer.importPaper(pdfURL: pdfURL, assetsDir: tempDir)
            Issue.record("Expected ImportError.notArxiv")
        } catch let error as ImportError {
            #expect(error == .notArxiv)
        }
    }

    // MARK: - ArxivIDDetector Tests

    @Test("detectArxivID handles filenames, version stripping, metadata, and page-1 text")
    func detectArxivIDVariants() throws {
        let fnURL = URL(fileURLWithPath: "/tmp/10_R2Vul_RLAIF_Distillation_2504.04699.pdf")
        #expect(ArxivImporter.detectArxivID(pdfURL: fnURL) == "2504.04699")

        let versionedURL = URL(fileURLWithPath: "/tmp/2504.04699v2.pdf")
        #expect(ArxivImporter.detectArxivID(pdfURL: versionedURL) == "2504.04699")

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DetectorTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let metaPDF = tempDir.appendingPathComponent("paper_meta.pdf")
        try makePDF(at: metaPDF, text: "Hello world", subject: "arXiv:2502.06215v1")
        #expect(ArxivImporter.detectArxivID(pdfURL: metaPDF) == "2502.06215")

        let pagePDF = tempDir.appendingPathComponent("paper_page1.pdf")
        try makePDF(at: pagePDF, text: "arXiv:2504.04699v2 [cs.SE] 7 Aug 2025\nR2Vul Title", subject: nil)
        #expect(ArxivImporter.detectArxivID(pdfURL: pagePDF) == "2504.04699")
    }

    @Test("detectArxivID on sample PDFs in Downloads (skipped if missing)")
    func detectSamplePDFs() throws {
        let root = URL(fileURLWithPath: "/Users/va/Downloads/david_lo_top10_papers", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else {
            return // Skip gracefully when sample folder is absent.
        }

        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        var pdfs: [URL] = []
        while let item = enumerator?.nextObject() as? URL {
            if item.pathExtension.lowercased() == "pdf" {
                pdfs.append(item)
            }
        }
        guard !pdfs.isEmpty else { return }

        for pdf in pdfs {
            let detected = ArxivImporter.detectArxivID(pdfURL: pdf)
            #expect(detected != nil, "Failed to detect arXiv ID for \(pdf.lastPathComponent)")
            if let detected {
                #expect(!detected.contains("v"), "Version suffix not stripped for \(pdf.lastPathComponent): \(detected)")
            }
        }
    }

    @Test func unorderedListStripsGenericLaTeXMLBullets() throws {
        let html = """
        <!doctype html><html><head><title>Bullets</title></head><body>
        <article class="ltx_document">
        <h1 class="ltx_title ltx_title_document">Bullets</h1>
        <section class="ltx_section"><h2 class="ltx_title ltx_title_section">Intro</h2>
        <ul class="ltx_itemize">
        <li class="ltx_item"><span class="ltx_tag ltx_tag_item">•</span> <div class="ltx_para"><p class="ltx_p"><span class="ltx_text ltx_font_bold">RQ1:</span> first item.</p></div></li>
        <li class="ltx_item"><span class="ltx_tag ltx_tag_item">–</span> <div class="ltx_para"><p class="ltx_p">second item.</p></div></li>
        <li class="ltx_item"><span class="ltx_tag ltx_tag_item">-</span> <div class="ltx_para"><p class="ltx_p">third item.</p></div></li>
        </ul>
        </section></article></body></html>
        """
        let paper = try LaTeXMLParser.parse(
            html: html,
            baseURL: URL(string: "https://arxiv.org/html/0000.00001")!,
            arxivID: "0000.00001"
        )
        let listItems: [[Inline]] = paper.blocks.flatMap { block -> [[Inline]] in
            if case .list(ordered: false, let items) = block.kind { return items }
            return []
        }
        #expect(listItems.count == 3)
        #expect(listItems[0].displayText.hasPrefix("RQ1:"))
        #expect(listItems[1].displayText.hasPrefix("second item."))
        #expect(listItems[2].displayText.hasPrefix("third item."))
        for item in listItems {
            let trimmed = item.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(!["•", "·", "-", "–", "—"].contains(String(trimmed.prefix(1))))
        }
    }

    // MARK: - Test PDF & URLProtocol Helpers

    private func makePDF(at url: URL, text: String, subject: String?) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        var info: [CFString: Any] = [:]
        if let subject {
            info[kCGPDFContextSubject] = subject
        }
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, info as CFDictionary) else {
            throw FixtureError.pdfCreationFailed
        }
        ctx.beginPDFPage(nil)
        let attr = NSAttributedString(string: text)
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textPosition = CGPoint(x: 50, y: 700)
        CTLineDraw(line, ctx)
        ctx.endPDFPage()
        ctx.closePDF()
    }
}

private enum FixtureError: Error {
    case missing(String)
    case pdfCreationFailed
}

private struct GridCoord: Hashable {
    let row: Int
    let col: Int
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static nonisolated(unsafe) var requestHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    static func setHandler(_ handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        lock.lock()
        requestHandler = handler
        lock.unlock()
    }

    private static func getHandler() -> (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))? {
        lock.lock()
        defer { lock.unlock() }
        return requestHandler
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.getHandler() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

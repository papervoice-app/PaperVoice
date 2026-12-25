import CoreGraphics
import Foundation
import PDFKit
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
typealias PlatformFont = NSFont
#elseif canImport(UIKit)
import UIKit
typealias PlatformFont = UIFont
#endif

// MARK: - Extracted Primitives

struct ExtractedSpan: Sendable {
    var text: String
    var bounds: CGRect
    var fontSize: CGFloat
    var fontName: String
    var isBold: Bool
    var isItalic: Bool
    var isMonospace: Bool
    var isMathFont: Bool
    var isSuperscript: Bool
    var isSubscript: Bool
    /// Size PDFKit reports for the characters. `fontSize` comes from the nearest drawing operator,
    /// which for small letters is sometimes a neighbour's.
    var pointSize: CGFloat?
    /// Baseline of the drawing operator that starts this span, when there is one of the same size.
    var ownBaseline: CGFloat?
    /// Raised or lowered inside a formula, from `pointSize` and the span's own drawing operator.
    /// Nil when the line was not measured; the two flags above are used then.
    var mathLevel: MathLevel?
}

enum MathLevel: Sendable {
    case base, sub, sup
    /// Small, but the page does not say whether it is raised or lowered.
    case unknown
}

struct ExtractedLine: Sendable {
    var id: Int
    var pageIndex: Int
    var text: String
    var spans: [ExtractedSpan]
    var bounds: CGRect
    var fontSize: CGFloat
    var fontName: String
    var isBold: Bool
    var isRotated: Bool
    var insideGraphic: Bool

    var minX: CGFloat { bounds.minX }
    var maxX: CGFloat { bounds.maxX }
    var minY: CGFloat { bounds.minY }
    var maxY: CGFloat { bounds.maxY }
    var midX: CGFloat { bounds.midX }
    var midY: CGFloat { bounds.midY }
}

struct PDFXObjectRegion: Sendable {
    var name: String
    var subtype: String
    var bounds: CGRect
}

struct ExtractedTextOp: Sendable {
    var baseFont: String
    var fontSize: CGFloat
    var position: CGPoint
    var angle: CGFloat
}

struct ExtractedPage: Sendable {
    var pageIndex: Int
    var pageBounds: CGRect
    var lines: [ExtractedLine]
    var textOps: [ExtractedTextOp]
    var xobjects: [PDFXObjectRegion]
    var vectorClusters: [CGRect]
    var horizontalRules: [CGRect]
}

// MARK: - Font Classification

enum FontClassifier {
    static func stripSubsetPrefix(_ name: String) -> String {
        // Subsetted PDF font names look like "ABCDEF+NimbusRomNo9L-Medi"
        if name.count > 7 {
            let idx = name.index(name.startIndex, offsetBy: 6)
            if name[idx] == "+" {
                let prefix = name[..<idx]
                if prefix.allSatisfy({ $0 >= "A" && $0 <= "Z" }) {
                    return String(name[name.index(after: idx)...])
                }
            }
        }
        return name
    }

    static func isMathFont(_ baseFont: String) -> Bool {
        let lower = baseFont.lowercased()
        let mathPrefixes = [
            "cmmi", "cmsy", "cmex", "msam", "msbm", "mtmi", "mtsy", "mtex",
            "txmi", "txsy", "txex", "pxmi", "pxsy", "pxex",
            "stixmath", "stixgeneral", "cambriamath", "latinmodernmath",
            "asanamath", "euler", "euclid", "stmary", "wasy", "rsfs", "bbm", "dsrom",
            "eufm", "eusm"
        ]
        if mathPrefixes.contains(where: { lower.contains($0) }) { return true }
        if lower.contains("math") && !lower.contains("mathematic") { return true }
        return false
    }

    static func isBoldFont(_ baseFont: String) -> Bool {
        let lower = baseFont.lowercased()
        if lower.contains("bold") || lower.contains("medi") || lower.contains("demi")
            || lower.contains("heavy") || lower.contains("black") || lower.contains("semibold")
            || lower.contains("cmbx") || lower.contains("cmb10") {
            return true
        }
        // TeX/Linux Libertine & Biolinum convention: ...TB or ...TBI
        if lower.hasSuffix("tb") || lower.hasSuffix("tbi") || lower.contains("-tb") {
            return true
        }
        return false
    }

    static func isItalicFont(_ baseFont: String) -> Bool {
        let lower = baseFont.lowercased()
        if lower.contains("ital") || lower.contains("obliq") || lower.contains("slant")
            || lower.contains("cmti") || lower.contains("cmsl") {
            return true
        }
        if lower.hasSuffix("ti") || lower.hasSuffix("tbi") {
            return true
        }
        return false
    }

    static func isMonospaceFont(_ baseFont: String) -> Bool {
        let lower = baseFont.lowercased()
        return lower.contains("mono") || lower.contains("courier") || lower.contains("consolas")
            || lower.contains("menlo") || lower.contains("cmtt") || lower.contains("lmtt")
            || lower.contains("nimbusmon") || lower.contains("inconsolata") || lower.contains("firacode")
    }
}

// MARK: - CoreGraphics Content Stream Scanner

private final class CGPDFPageScanner {
    struct GraphicState {
        var ctm: CGAffineTransform = .identity
        var fontKey: String = ""
        var fontSize: CGFloat = 0
    }

    var stateStack: [GraphicState] = [GraphicState()]
    var tm: CGAffineTransform = .identity
    var tlm: CGAffineTransform = .identity
    var leading: CGFloat = 0

    var fonts: [String: String] = [:]
    var xobjectDefs: [String: (subtype: String, bbox: CGRect)] = [:]

    var textOps: [ExtractedTextOp] = []
    var xobjects: [PDFXObjectRegion] = []
    var horizontalRules: [CGRect] = []
    var vectorRects: [CGRect] = []

    var currentPathBounds: CGRect = .null
    var pageArea: CGFloat = 1

    func scan(page: CGPDFPage, pageBounds: CGRect) {
        pageArea = max(pageBounds.width * pageBounds.height, 1)
        loadResources(from: page.dictionary)

        guard let table = CGPDFOperatorTableCreate() else { return }
        registerOperators(table)

        let cs = CGPDFContentStreamCreateWithPage(page)
        let scanner = CGPDFScannerCreate(cs, table, Unmanaged.passUnretained(self).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        CGPDFContentStreamRelease(cs)
    }

    private func loadResources(from pageDict: CGPDFDictionaryRef?) {
        guard let pageDict else { return }
        // Walk up parent /Pages if Resources is inherited, then overlay page-level Resources.
        var dicts: [CGPDFDictionaryRef] = []
        var cur: CGPDFDictionaryRef? = pageDict
        while let d = cur {
            dicts.append(d)
            var parent: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(d, "Parent", &parent) {
                cur = parent
            } else {
                cur = nil
            }
        }
        for d in dicts.reversed() {
            var res: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(d, "Resources", &res), let res {
                extractFonts(from: res)
                extractXObjects(from: res)
            }
        }
    }

    private func extractFonts(from res: CGPDFDictionaryRef) {
        var fontDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(res, "Font", &fontDict), let fontDict else { return }
        CGPDFDictionaryApplyBlock(fontDict, { key, obj, ctx in
            guard let ctx else { return true }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(ctx).takeUnretainedValue()
            var fd: CGPDFDictionaryRef?
            if CGPDFObjectGetValue(obj, .dictionary, &fd), let fd {
                var bf: UnsafePointer<Int8>?
                if CGPDFDictionaryGetName(fd, "BaseFont", &bf), let bf {
                    me.fonts[String(cString: key)] = FontClassifier.stripSubsetPrefix(String(cString: bf))
                }
            }
            return true
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func extractXObjects(from res: CGPDFDictionaryRef) {
        var xobjDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(res, "XObject", &xobjDict), let xobjDict else { return }
        CGPDFDictionaryApplyBlock(xobjDict, { key, obj, ctx in
            guard let ctx else { return true }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(ctx).takeUnretainedValue()
            var stream: CGPDFStreamRef?
            if CGPDFObjectGetValue(obj, .stream, &stream), let stream,
               let sdict = CGPDFStreamGetDictionary(stream) {
                var subPtr: UnsafePointer<Int8>?
                CGPDFDictionaryGetName(sdict, "Subtype", &subPtr)
                let subtype = subPtr.map { String(cString: $0) } ?? ""
                var rect = CGRect(x: 0, y: 0, width: 1, height: 1)
                var bboxArr: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(sdict, "BBox", &bboxArr), let bboxArr,
                   CGPDFArrayGetCount(bboxArr) == 4 {
                    var vals: [CGPDFReal] = [0, 0, 0, 0]
                    for i in 0..<4 { CGPDFArrayGetNumber(bboxArr, i, &vals[i]) }
                    rect = CGRect(x: vals[0], y: vals[1], width: vals[2] - vals[0], height: vals[3] - vals[1]).standardized
                }
                me.xobjectDefs[String(cString: key)] = (subtype, rect)
            }
            return true
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func recordTextOp() {
        guard let st = stateStack.last else { return }
        let full = tm.concatenating(st.ctm)
        let scale = hypot(full.a, full.b)
        let angle = atan2(full.b, full.a)
        let bf = fonts[st.fontKey] ?? st.fontKey
        textOps.append(ExtractedTextOp(
            baseFont: bf,
            fontSize: st.fontSize * scale,
            position: CGPoint(x: full.tx, y: full.ty),
            angle: angle
        ))
    }

    private func addPathPoint(_ p: CGPoint) {
        let pt = p.applying(stateStack.last?.ctm ?? .identity)
        let r = CGRect(origin: pt, size: .zero)
        currentPathBounds = currentPathBounds.isNull ? r : currentPathBounds.union(r)
    }

    private func finishPath(painted: Bool) {
        defer { currentPathBounds = .null }
        guard painted, !currentPathBounds.isNull else { return }
        let b = currentPathBounds.standardized
        let area = b.width * b.height
        if area > pageArea * 0.85 { return }
        if b.height <= 3.5 && b.width >= 20 {
            horizontalRules.append(b)
        } else if b.width >= 6 || b.height >= 6 {
            vectorRects.append(b)
        }
    }

    private func registerOperators(_ table: CGPDFOperatorTableRef) {
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            if let last = me.stateStack.last { me.stateStack.append(last) }
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            if me.stateStack.count > 1 { me.stateStack.removeLast() }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            var f: CGPDFReal = 0, e: CGPDFReal = 0, d: CGPDFReal = 0, c: CGPDFReal = 0, b: CGPDFReal = 0, a: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &f), CGPDFScannerPopNumber(scanner, &e),
                  CGPDFScannerPopNumber(scanner, &d), CGPDFScannerPopNumber(scanner, &c),
                  CGPDFScannerPopNumber(scanner, &b), CGPDFScannerPopNumber(scanner, &a) else { return }
            let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
            let idx = me.stateStack.count - 1
            me.stateStack[idx].ctm = m.concatenating(me.stateStack[idx].ctm)
        }
        CGPDFOperatorTableSetCallback(table, "BT") { _, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            me.tm = .identity
            me.tlm = .identity
        }
        CGPDFOperatorTableSetCallback(table, "Tf") { scanner, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            var size: CGPDFReal = 0
            var namePtr: UnsafePointer<Int8>?
            guard CGPDFScannerPopNumber(scanner, &size),
                  CGPDFScannerPopName(scanner, &namePtr) else { return }
            let idx = me.stateStack.count - 1
            me.stateStack[idx].fontKey = namePtr.map { String(cString: $0) } ?? ""
            me.stateStack[idx].fontSize = CGFloat(size)
        }
        CGPDFOperatorTableSetCallback(table, "Tm") { scanner, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            var f: CGPDFReal = 0, e: CGPDFReal = 0, d: CGPDFReal = 0, c: CGPDFReal = 0, b: CGPDFReal = 0, a: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &f), CGPDFScannerPopNumber(scanner, &e),
                  CGPDFScannerPopNumber(scanner, &d), CGPDFScannerPopNumber(scanner, &c),
                  CGPDFScannerPopNumber(scanner, &b), CGPDFScannerPopNumber(scanner, &a) else { return }
            let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
            me.tm = m; me.tlm = m
        }
        CGPDFOperatorTableSetCallback(table, "Td") { scanner, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            var ty: CGPDFReal = 0, tx: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &ty), CGPDFScannerPopNumber(scanner, &tx) else { return }
            let m = CGAffineTransform(translationX: tx, y: ty).concatenating(me.tlm)
            me.tm = m; me.tlm = m
        }
        CGPDFOperatorTableSetCallback(table, "TD") { scanner, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            var ty: CGPDFReal = 0, tx: CGPDFReal = 0
            guard CGPDFScannerPopNumber(scanner, &ty), CGPDFScannerPopNumber(scanner, &tx) else { return }
            me.leading = -CGFloat(ty)
            let m = CGAffineTransform(translationX: tx, y: ty).concatenating(me.tlm)
            me.tm = m; me.tlm = m
        }
        CGPDFOperatorTableSetCallback(table, "T*") { _, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            let m = CGAffineTransform(translationX: 0, y: -me.leading).concatenating(me.tlm)
            me.tm = m; me.tlm = m
        }
        CGPDFOperatorTableSetCallback(table, "TL") { scanner, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            var v: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &v) { me.leading = CGFloat(v) }
        }
        for op in ["Tj", "TJ", "'", "\""] {
            CGPDFOperatorTableSetCallback(table, op) { _, info in
                guard let info else { return }
                Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue().recordTextOp()
            }
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            var namePtr: UnsafePointer<Int8>?
            guard CGPDFScannerPopName(scanner, &namePtr) else { return }
            let name = namePtr.map { String(cString: $0) } ?? ""
            if let def = me.xobjectDefs[name] {
                let ctm = me.stateStack.last?.ctm ?? .identity
                let rect = def.bbox.applying(ctm).standardized
                if rect.width * rect.height < me.pageArea * 0.85,
                   rect.width >= 15, rect.height >= 15 {
                    me.xobjects.append(PDFXObjectRegion(name: name, subtype: def.subtype, bounds: rect))
                }
            }
        }
        // Path construction & painting operators for vector graphics
        for op in ["m", "l"] {
            CGPDFOperatorTableSetCallback(table, op) { scanner, info in
                guard let info else { return }
                let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
                var y: CGPDFReal = 0, x: CGPDFReal = 0
                if CGPDFScannerPopNumber(scanner, &y), CGPDFScannerPopNumber(scanner, &x) {
                    me.addPathPoint(CGPoint(x: x, y: y))
                }
            }
        }
        CGPDFOperatorTableSetCallback(table, "c") { scanner, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            var y3: CGPDFReal = 0, x3: CGPDFReal = 0, y2: CGPDFReal = 0, x2: CGPDFReal = 0, y1: CGPDFReal = 0, x1: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &y3), CGPDFScannerPopNumber(scanner, &x3),
               CGPDFScannerPopNumber(scanner, &y2), CGPDFScannerPopNumber(scanner, &x2),
               CGPDFScannerPopNumber(scanner, &y1), CGPDFScannerPopNumber(scanner, &x1) {
                me.addPathPoint(CGPoint(x: x1, y: y1))
                me.addPathPoint(CGPoint(x: x2, y: y2))
                me.addPathPoint(CGPoint(x: x3, y: y3))
            }
        }
        CGPDFOperatorTableSetCallback(table, "re") { scanner, info in
            guard let info else { return }
            let me = Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue()
            var h: CGPDFReal = 0, w: CGPDFReal = 0, y: CGPDFReal = 0, x: CGPDFReal = 0
            if CGPDFScannerPopNumber(scanner, &h), CGPDFScannerPopNumber(scanner, &w),
               CGPDFScannerPopNumber(scanner, &y), CGPDFScannerPopNumber(scanner, &x) {
                me.addPathPoint(CGPoint(x: x, y: y))
                me.addPathPoint(CGPoint(x: x + w, y: y + h))
            }
        }
        for op in ["S", "s", "f", "F", "f*", "B", "B*", "b", "b*"] {
            CGPDFOperatorTableSetCallback(table, op) { _, info in
                guard let info else { return }
                Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue().finishPath(painted: true)
            }
        }
        CGPDFOperatorTableSetCallback(table, "n") { _, info in
            guard let info else { return }
            Unmanaged<CGPDFPageScanner>.fromOpaque(info).takeUnretainedValue().finishPath(painted: false)
        }
    }
}

// MARK: - Page & Document Text Extraction

enum TextExtractor {
    static func extractDocument(_ doc: PDFDocument) -> (pages: [ExtractedPage], bodyFontSize: CGFloat) {
        var pages: [ExtractedPage] = []
        pages.reserveCapacity(doc.pageCount)

        for index in 0..<doc.pageCount {
            guard let page = doc.page(at: index) else { continue }
            pages.append(extractPage(page, pageIndex: index))
        }

        let bodyFontSize = estimateBodyFontSize(pages: pages)
        return (pages, bodyFontSize)
    }

    static func extractPage(_ page: PDFPage, pageIndex: Int) -> ExtractedPage {
        let cropBox = page.bounds(for: .cropBox)
        let normalizedBounds = CGRect(origin: .zero, size: cropBox.size)

        // 1. CoreGraphics stream scan for real BaseFont names, XObjects, and vector paths
        let cgScanner = CGPDFPageScanner()
        if let cgPage = page.pageRef {
            cgScanner.scan(page: cgPage, pageBounds: cropBox)
        }

        let shift: (CGRect) -> CGRect = { r in
            r.offsetBy(dx: -cropBox.minX, dy: -cropBox.minY)
        }
        let textOps = cgScanner.textOps.map { op in
            ExtractedTextOp(
                baseFont: op.baseFont,
                fontSize: op.fontSize,
                position: CGPoint(x: op.position.x - cropBox.minX, y: op.position.y - cropBox.minY),
                angle: op.angle
            )
        }
        let xobjects = cgScanner.xobjects.map {
            PDFXObjectRegion(name: $0.name, subtype: $0.subtype, bounds: shift($0.bounds))
        }
        let horizontalRules = cgScanner.horizontalRules.map(shift)
        let vectorClusters = clusterRects(cgScanner.vectorRects.map(shift), gap: 14)

        // 2. PDFKit attributedString for Unicode text + precise bounds
        var rawLines: [ExtractedLine] = []
        var scriptStack = ScriptStack()
        if let attr = page.attributedString, attr.length > 0 {
            let fullString = attr.string as NSString
            let lineStrings = fullString.components(separatedBy: "\n")
            var utf16Pos = 0

            for lineStr in lineStrings {
                let len = lineStr.utf16.count
                let lineRange = NSRange(location: utf16Pos, length: len)
                utf16Pos += len + 1

                let trimmed = lineStr.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, len > 0 else { continue }

                let lineBounds = selectionBounds(page: page, range: lineRange, cropOrigin: cropBox.origin)
                guard !lineBounds.isEmpty, lineBounds.width > 0.2, lineBounds.height > 0.2 else { continue }

                var spans: [ExtractedSpan] = []
                attr.enumerateAttributes(in: lineRange, options: []) { attrs, runRange, _ in
                    let sub = fullString.substring(with: runRange)
                    guard !sub.isEmpty else { return }
                    let runBounds = selectionBounds(page: page, range: runRange, cropOrigin: cropBox.origin)
                    let effectiveBounds = runBounds.isEmpty ? lineBounds : runBounds

                    let nsFont = attrs[.font] as? PlatformFont
                    let ptSize = nsFont?.pointSize ?? 10.0
                    let subRanges = splitRunByTextOps(
                        page: page,
                        fullString: fullString,
                        runRange: runRange,
                        runBounds: effectiveBounds,
                        ptSize: ptSize,
                        cropOrigin: cropBox.origin,
                        textOps: textOps
                    )

                    for (subRange, subBounds, matchedOp) in subRanges {
                        let subText = fullString.substring(with: subRange)
                        guard !subText.isEmpty else { continue }
                        let fontName = matchedOp?.baseFont ?? (nsFont?.fontName ?? "Unknown")

                        let isBold = FontClassifier.isBoldFont(fontName) || fontHasBoldTrait(nsFont)
                        let isItalic = FontClassifier.isItalicFont(fontName) || fontHasItalicTrait(nsFont)
                        let isMono = FontClassifier.isMonospaceFont(fontName)
                        let isMath = FontClassifier.isMathFont(fontName)

                        spans.append(ExtractedSpan(
                            text: subText,
                            bounds: subBounds,
                            fontSize: matchedOp?.fontSize ?? ptSize,
                            fontName: fontName,
                            isBold: isBold,
                            isItalic: isItalic,
                            isMonospace: isMono,
                            isMathFont: isMath,
                            isSuperscript: false,
                            isSubscript: false,
                            pointSize: ptSize
                        ))
                    }
                }

                guard !spans.isEmpty else { continue }
                assignOwnBaselines(&spans, textOps: textOps, stack: &scriptStack)
                let rowSpanGroups = splitSpansByVisualRow(spans)
                for group in rowSpanGroups {
                    let groupBounds = group.dropFirst().reduce(group[0].bounds) { $0.union($1.bounds) }
                    let mergedLine = buildLine(
                        id: rawLines.count,
                        pageIndex: pageIndex,
                        spans: group,
                        bounds: groupBounds,
                        textOps: textOps,
                        xobjects: xobjects
                    )
                    rawLines.append(mergedLine)
                }
            }
        }

        // 3. Merge fragments split across '\n' on the same visual row inside the same column
        let mergedLines = mergeSameRowFragments(rawLines, pageWidth: normalizedBounds.width)

        return ExtractedPage(
            pageIndex: pageIndex,
            pageBounds: normalizedBounds,
            lines: mergedLines,
            textOps: textOps,
            xobjects: xobjects,
            vectorClusters: vectorClusters,
            horizontalRules: horizontalRules
        )
    }

    /// Splits a PDFKit `\n`-segment if consecutive spans jump vertically onto a different visual row (e.g. header + body line).
    private static func splitSpansByVisualRow(_ spans: [ExtractedSpan]) -> [[ExtractedSpan]] {
        guard spans.count > 1 else { return [spans] }
        var groups: [[ExtractedSpan]] = [[spans[0]]]
        for span in spans.dropFirst() {
            let trimmed = span.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                groups[groups.count - 1].append(span)
                continue
            }
            let currentNonEmpty = groups[groups.count - 1].last {
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if let prev = currentNonEmpty {
                let isVertical = span.bounds.height > max(span.bounds.width * 2.5, 28)
                    || prev.bounds.height > max(prev.bounds.width * 2.5, 28)
                let jump = abs(prev.bounds.midY - span.bounds.midY)
                let threshold = max(prev.fontSize, span.fontSize) * 1.15
                if !isVertical && jump > threshold {
                    groups.append([span])
                    continue
                }
            }
            groups[groups.count - 1].append(span)
        }
        return groups.filter { group in
            group.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
    }

    private static func selectionBounds(page: PDFPage, range: NSRange, cropOrigin: CGPoint) -> CGRect {
        if let sel = page.selection(for: range) {
            let b = sel.bounds(for: page)
            if !b.isNull && !b.isEmpty {
                return b.offsetBy(dx: -cropOrigin.x, dy: -cropOrigin.y)
            }
        }
        var unionRect = CGRect.null
        for idx in range.location..<(range.location + range.length) {
            let cb = page.characterBounds(at: idx)
            if !cb.isNull && !cb.isEmpty {
                unionRect = unionRect.isNull ? cb : unionRect.union(cb)
            }
        }
        return unionRect.isNull ? .zero : unionRect.offsetBy(dx: -cropOrigin.x, dy: -cropOrigin.y)
    }

    private static func splitRunByTextOps(
        page: PDFPage,
        fullString: NSString,
        runRange: NSRange,
        runBounds: CGRect,
        ptSize: CGFloat,
        cropOrigin: CGPoint,
        textOps: [ExtractedTextOp]
    ) -> [(range: NSRange, bounds: CGRect, op: ExtractedTextOp?)] {
        let initialOp = matchTextOp(for: runBounds, in: textOps)
        guard runRange.length >= 4, runBounds.width > ptSize * 1.5 else {
            return [(runRange, runBounds, initialOp)]
        }

        // Collect textOps on the same baseline inside this run
        let opsInRun = textOps.filter { op in
            abs(op.position.y - runBounds.minY) <= max(ptSize * 0.55, 5.0)
                && abs(op.fontSize - ptSize) <= max(ptSize * 0.35, 2.5)
                && op.position.x >= runBounds.minX - 6
                && op.position.x <= runBounds.maxX + 2
        }.sorted { $0.position.x < $1.position.x }

        guard opsInRun.count >= 2 else {
            return [(runRange, runBounds, initialOp)]
        }

        func styleSignature(_ op: ExtractedTextOp) -> (Bool, Bool, Bool, Bool) {
            (
                FontClassifier.isBoldFont(op.baseFont),
                FontClassifier.isItalicFont(op.baseFont),
                FontClassifier.isMonospaceFont(op.baseFont),
                FontClassifier.isMathFont(op.baseFont)
            )
        }

        // Keep only ops where the style changes significantly past runBounds.minX
        var transitions: [(x: CGFloat, op: ExtractedTextOp)] = []
        var curSig = styleSignature(opsInRun[0])
        for op in opsInRun.dropFirst() {
            let sig = styleSignature(op)
            if sig != curSig && op.position.x > runBounds.minX + ptSize * 0.4 && op.position.x < runBounds.maxX - ptSize * 0.4 {
                transitions.append((op.position.x, op))
                curSig = sig
            }
        }

        guard !transitions.isEmpty else {
            return [(runRange, runBounds, initialOp)]
        }

        var result: [(range: NSRange, bounds: CGRect, op: ExtractedTextOp?)] = []
        var curLoc = runRange.location
        let endLoc = runRange.location + runRange.length
        var curOp: ExtractedTextOp? = opsInRun[0]

        for (splitX, nextOp) in transitions {
            let remLen = endLoc - curLoc
            guard remLen >= 2 else { break }

            // Binary search for the smallest k in 1...remLen whose prefix selection maxX > splitX + 1.0
            var lo = 1
            var hi = remLen
            var splitOffset = remLen
            while lo <= hi {
                let mid = (lo + hi) / 2
                let b = selectionBounds(page: page, range: NSRange(location: curLoc, length: mid), cropOrigin: cropOrigin)
                if b.maxX > splitX + 1.0 {
                    splitOffset = mid - 1
                    hi = mid - 1
                } else {
                    lo = mid + 1
                }
            }

            // Include trailing whitespace of the previous span in the next span if split landed on the first non-space char
            if splitOffset > 0 && splitOffset < remLen {
                // Avoid splitting inside an escape or empty slice
                let partRange = NSRange(location: curLoc, length: splitOffset)
                let partBounds = selectionBounds(page: page, range: partRange, cropOrigin: cropOrigin)
                result.append((partRange, partBounds.isEmpty ? runBounds : partBounds, curOp))
                curLoc += splitOffset
                curOp = nextOp
            }
        }

        if curLoc < endLoc {
            let tailRange = NSRange(location: curLoc, length: endLoc - curLoc)
            let tailBounds = selectionBounds(page: page, range: tailRange, cropOrigin: cropOrigin)
            result.append((tailRange, tailBounds.isEmpty ? runBounds : tailBounds, curOp))
        }

        return result.isEmpty ? [(runRange, runBounds, initialOp)] : result
    }

    private static func matchTextOp(for bounds: CGRect, in textOps: [ExtractedTextOp]) -> ExtractedTextOp? {
        var best: ExtractedTextOp?
        var bestScore = CGFloat.greatestFiniteMagnitude
        for op in textOps {
            let dy = abs(op.position.y - bounds.minY)
            if dy > 10 { continue }
            guard op.position.x >= bounds.minX - 8 && op.position.x <= bounds.maxX + 6 else { continue }
            // Prefer ops starting near bounds.minX (left origin of the run) rather than trailing subscripts at bounds.maxX
            let dx = abs(op.position.x - bounds.minX)
            let score = dy * 4 + dx * 1.5
            if score < bestScore {
                bestScore = score
                best = op
            }
        }
        return best
    }

    /// The previous span and how many spans before it started at the same place.
    struct ScriptStack {
        var size: CGFloat = 0
        var box = CGRect.null
        var index = 0
    }

    /// Finds each span's own drawing operator: same start, same size. A raised and a lowered script
    /// printed one above the other start at the same x; their operators come in the order of the text.
    /// PDFKit can break the line between such a pair, so `stack` carries over from one line to the next.
    static func assignOwnBaselines(_ spans: inout [ExtractedSpan], textOps: [ExtractedTextOp], stack: inout ScriptStack) {
        for i in spans.indices {
            guard let size = spans[i].pointSize else { continue }
            let bounds = spans[i].bounds
            if abs(stack.size - size) <= 0.6, abs(stack.box.minX - bounds.minX) <= 1.5,
               abs(stack.box.midY - bounds.midY) <= size * 1.5 {
                stack.index += 1
            } else {
                stack.index = 0
            }
            stack.size = size
            stack.box = bounds
            let own = textOps.filter {
                abs($0.fontSize - size) <= 0.6
                    && abs($0.position.x - bounds.minX) <= 1.5
                    && $0.position.y > bounds.minY - size * 0.5
                    && $0.position.y < bounds.maxY
            }
            spans[i].ownBaseline = stack.index < own.count ? own[stack.index].position.y : nil
        }
    }

    /// Sets `mathLevel` on every span of a finished line. Only formulas inside sentences use it.
    static func assignMathLevels(_ spans: inout [ExtractedSpan]) {
        var charsBySize: [CGFloat: Int] = [:]
        for span in spans {
            guard let size = span.pointSize else { continue }   // a space added between fragments
            charsBySize[(size * 2).rounded() / 2, default: 0] += span.text.filter { !$0.isWhitespace }.count
        }
        // The line's normal size is the largest one that is more than a stray character. A formula
        // such as D_construct ∩ D_eval has more small letters than normal ones.
        let total = charsBySize.values.reduce(0, +)
        guard total > 0, let normalSize = charsBySize.filter({ $0.value * 10 >= total }).keys.max() else { return }
        func isSmall(_ span: ExtractedSpan) -> Bool { (span.pointSize ?? 0) <= normalSize * 0.78 }

        let baselines = spans.filter { !isSmall($0) }.compactMap(\.ownBaseline).sorted()
        let baseline = baselines.isEmpty ? nil : baselines[baselines.count / 2]
        for i in spans.indices {
            guard spans[i].pointSize != nil, isSmall(spans[i]) else {
                spans[i].mathLevel = .base
                continue
            }
            guard let baseline, let own = spans[i].ownBaseline else {
                spans[i].mathLevel = .unknown
                continue
            }
            let rise = own - baseline
            spans[i].mathLevel = rise > normalSize * 0.14 ? .sup : rise < -normalSize * 0.08 ? .sub : .unknown
        }
    }

    private static func buildLine(
        id: Int,
        pageIndex: Int,
        spans: [ExtractedSpan],
        bounds: CGRect,
        textOps: [ExtractedTextOp],
        xobjects: [PDFXObjectRegion]
    ) -> ExtractedLine {
        // Determine dominant font size (weighted by non-whitespace char count)
        var sizeCounts: [CGFloat: Int] = [:]
        var fontCounts: [String: Int] = [:]
        var boldChars = 0
        var totalChars = 0

        for span in spans {
            let c = span.text.trimmingCharacters(in: .whitespaces).count
            guard c > 0 else { continue }
            let rounded = (span.fontSize * 2).rounded() / 2
            sizeCounts[rounded, default: 0] += c
            fontCounts[span.fontName, default: 0] += c
            if span.isBold { boldChars += c }
            totalChars += c
        }

        let domSize = sizeCounts.max(by: { $0.value < $1.value })?.key ?? (spans.first?.fontSize ?? 10)
        let domFont = fontCounts.max(by: { $0.value < $1.value })?.key ?? (spans.first?.fontName ?? "")

        // Mark superscript / subscript spans relative to dominant size & PDF text-matrix baseline
        let mainSpans = spans.filter { ($0.fontSize * 2).rounded() / 2 >= domSize - 0.5 }
        let mainMidY: CGFloat = mainSpans.isEmpty ? bounds.midY : (mainSpans.map(\.bounds.midY).reduce(0, +) / CGFloat(mainSpans.count))
        let mainOpYs = mainSpans.compactMap { matchTextOp(for: $0.bounds, in: textOps)?.position.y }
        let mainBaselineY: CGFloat? = mainOpYs.isEmpty ? nil : (mainOpYs.reduce(0, +) / CGFloat(mainOpYs.count))

        let taggedSpans = spans.map { s -> ExtractedSpan in
            var copy = s
            let trimmed = s.text.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty && s.fontSize <= domSize * 0.78 && trimmed.count <= 12 {
                if let baseY = mainBaselineY, let opY = matchTextOp(for: s.bounds, in: textOps)?.position.y {
                    if opY > baseY + domSize * 0.14 {
                        copy.isSuperscript = true
                    } else if opY < baseY - domSize * 0.12 {
                        copy.isSubscript = true
                    }
                } else if s.bounds.midY > mainMidY + domSize * 0.14 {
                    copy.isSuperscript = true
                } else if s.bounds.midY < mainMidY - domSize * 0.14 {
                    copy.isSubscript = true
                }
            }
            return copy
        }

        let text = taggedSpans.map(\.text).joined()
        let trimmedCount = text.trimmingCharacters(in: .whitespacesAndNewlines).count
        let opAngle = matchTextOp(for: bounds, in: textOps)?.angle ?? 0
        let isRotatedAngle = abs(sin(opAngle)) > 0.5
        let isVerticalShape = bounds.height > max(bounds.width * 2.5, 28) && trimmedCount >= 5
        let isRotated = isRotatedAngle || isVerticalShape

        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let insideGraphic = xobjects.contains { xobj in
            xobj.bounds.width >= 50 && xobj.bounds.height >= 40 && xobj.bounds.insetBy(dx: -2, dy: -2).contains(center)
        }

        return ExtractedLine(
            id: id,
            pageIndex: pageIndex,
            text: text,
            spans: taggedSpans,
            bounds: bounds,
            fontSize: domSize,
            fontName: domFont,
            isBold: totalChars > 0 && Double(boldChars) / Double(totalChars) >= 0.6,
            isRotated: isRotated,
            insideGraphic: insideGraphic
        )
    }

    private static func mergeSameRowFragments(_ lines: [ExtractedLine], pageWidth: CGFloat) -> [ExtractedLine] {
        guard !lines.isEmpty else { return lines }
        var result: [ExtractedLine] = []
        let pageMidX = pageWidth * 0.5

        for line in lines {
            guard !line.isRotated else {
                result.append(line)
                continue
            }
            if let prevIdx = result.lastIndex(where: { prev in
                guard !prev.isRotated else { return false }
                let tol = max(prev.fontSize, line.fontSize) * 0.45
                guard abs(prev.midY - line.midY) <= tol else { return false }
                // Avoid merging across a two-column gutter unless the right fragment is a trailing equation number "(n)"
                let crossesGutter = prev.maxX <= pageMidX + 2 && line.minX >= pageMidX - 2
                let isTrailingEqNum = line.text.trimmingCharacters(in: .whitespaces).range(
                    of: #"^\(\d+(?:\.\d+)?\)$"#, options: .regularExpression
                ) != nil
                if crossesGutter && !isTrailingEqNum { return false }
                // Must be in left-to-right order and reasonably close (or trailing equation number)
                let gap = line.minX - prev.maxX
                return gap >= -8 && (gap <= 45 || isTrailingEqNum)
            }) {
                var prev = result[prevIdx]
                let gap = line.minX - prev.maxX
                let needsSpace = gap > max(prev.fontSize, line.fontSize) * 0.2
                    && !prev.text.hasSuffix(" ") && !line.text.hasPrefix(" ")
                var appendedSpans = line.spans
                if needsSpace {
                    appendedSpans.insert(ExtractedSpan(
                        text: " ",
                        bounds: CGRect(x: prev.maxX, y: prev.minY, width: max(gap, 1), height: prev.bounds.height),
                        fontSize: prev.fontSize,
                        fontName: prev.fontName,
                        isBold: false, isItalic: false, isMonospace: false, isMathFont: false,
                        isSuperscript: false, isSubscript: false
                    ), at: 0)
                }
                let combinedSpans = prev.spans + appendedSpans
                let combinedBounds = prev.bounds.union(line.bounds)
                prev = ExtractedLine(
                    id: prev.id,
                    pageIndex: prev.pageIndex,
                    text: combinedSpans.map(\.text).joined(),
                    spans: combinedSpans,
                    bounds: combinedBounds,
                    fontSize: max(prev.fontSize, line.fontSize),
                    fontName: prev.fontName,
                    isBold: prev.isBold && line.isBold,
                    isRotated: false,
                    insideGraphic: prev.insideGraphic && line.insideGraphic
                )
                result[prevIdx] = prev
            } else {
                result.append(line)
            }
        }

        // Re-index line IDs cleanly
        return result.enumerated().map { idx, l in
            var copy = l
            assignMathLevels(&copy.spans)
            copy.id = idx
            return copy
        }
    }

    private static func estimateBodyFontSize(pages: [ExtractedPage]) -> CGFloat {
        var counts: [CGFloat: Int] = [:]
        for page in pages {
            for line in page.lines where !line.isRotated && !line.insideGraphic {
                let len = line.text.trimmingCharacters(in: .whitespaces).count
                guard len >= 15 else { continue }
                let rounded = (line.fontSize * 2).rounded() / 2
                counts[rounded, default: 0] += len
            }
        }
        return counts.max(by: { $0.value < $1.value })?.key ?? 10.0
    }

    private static func clusterRects(_ rects: [CGRect], gap: CGFloat) -> [CGRect] {
        var clusters: [CGRect] = []
        for r in rects {
            let expanded = r.insetBy(dx: -gap, dy: -gap)
            var merged = r
            var remaining: [CGRect] = []
            for c in clusters {
                if c.intersects(expanded) {
                    merged = merged.union(c)
                } else {
                    remaining.append(c)
                }
            }
            remaining.append(merged)
            clusters = remaining
        }
        return clusters.filter { $0.width >= 40 && $0.height >= 30 }
    }

    private static func fontHasBoldTrait(_ font: PlatformFont?) -> Bool {
        guard let font else { return false }
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        return font.fontDescriptor.symbolicTraits.contains(.bold)
        #elseif canImport(UIKit)
        return font.fontDescriptor.symbolicTraits.contains(.traitBold)
        #else
        return false
        #endif
    }

    private static func fontHasItalicTrait(_ font: PlatformFont?) -> Bool {
        guard let font else { return false }
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        return font.fontDescriptor.symbolicTraits.contains(.italic)
        #elseif canImport(UIKit)
        return font.fontDescriptor.symbolicTraits.contains(.traitItalic)
        #else
        return false
        #endif
    }
}

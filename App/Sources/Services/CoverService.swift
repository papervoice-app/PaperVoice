import Foundation
import ImageIO
import Observation
import PaperModel
import PDFKit
import SwiftUI
import UIKit

struct CoverColor: Sendable, Hashable {
    let red: Double
    let green: Double
    let blue: Double

    var color: Color {
        Color(red: red, green: green, blue: blue)
    }
}

struct PaperMetrics: Sendable, Hashable {
    let abstractExcerpt: String?
    let sectionCount: Int
    let figureCount: Int
    let pageCount: Int?
    let estimatedMinutes: Int
}

@Observable
@MainActor
final class CoverEntry {
    var coverImage: UIImage?
    var heroFigureImage: UIImage?
    var heroFigureCaption: String?
    var dominantColor: CoverColor?
    var metrics: PaperMetrics?
    var isLoading: Bool = false
    var hasLoadedOnce: Bool = false
}

private struct GeneratedCoverPayload: Sendable {
    let coverImage: UIImage?
    let heroFigureImage: UIImage?
    let heroFigureCaption: String?
    let dominantColor: CoverColor?
    let metrics: PaperMetrics
}

@Observable
@MainActor
final class CoverService {
    private var entries: [UUID: CoverEntry] = [:]
    private var inFlightTasks: [UUID: Task<Void, Never>] = [:]
    private var loadedSignatureByPaperID: [UUID: String] = [:]

    func entry(for paperID: UUID) -> CoverEntry {
        if let existing = entries[paperID] {
            return existing
        }
        let created = CoverEntry()
        entries[paperID] = created
        return created
    }

    func invalidate(paperID: UUID) {
        inFlightTasks[paperID]?.cancel()
        inFlightTasks.removeValue(forKey: paperID)
        loadedSignatureByPaperID.removeValue(forKey: paperID)
        entries.removeValue(forKey: paperID)
    }

    func ensureLoaded(for paper: Paper, paperDirectory: URL) async {
        let targetEntry = entry(for: paper.id)
        let signature = Self.cacheSignature(for: paper)
        let coverCacheURL = paperDirectory.appendingPathComponent("cover.jpg")
        let cacheExists = FileManager.default.fileExists(atPath: coverCacheURL.path)
        let hasCoverSource = Self.hasCoverSource(paper: paper, paperDirectory: paperDirectory)

        if targetEntry.hasLoadedOnce,
           loadedSignatureByPaperID[paper.id] == signature,
           (!hasCoverSource || cacheExists) {
            return
        }

        if let existingTask = inFlightTasks[paper.id] {
            await existingTask.value
            return
        }

        targetEntry.isLoading = true

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let payload = await Task.detached(priority: .userInitiated) {
                Self.buildPayload(paper: paper, paperDirectory: paperDirectory)
            }.value

            guard !Task.isCancelled else {
                targetEntry.isLoading = false
                self.inFlightTasks.removeValue(forKey: paper.id)
                return
            }

            targetEntry.coverImage = payload.coverImage
            targetEntry.heroFigureImage = payload.heroFigureImage
            targetEntry.heroFigureCaption = payload.heroFigureCaption
            targetEntry.dominantColor = payload.dominantColor
            targetEntry.metrics = payload.metrics
            targetEntry.hasLoadedOnce = true
            targetEntry.isLoading = false
            self.loadedSignatureByPaperID[paper.id] = signature
            self.inFlightTasks.removeValue(forKey: paper.id)
        }

        inFlightTasks[paper.id] = task
        await task.value
    }

    nonisolated private static func cacheSignature(for paper: Paper) -> String {
        "\(paper.source.rawValue)-\(paper.coverImagePath ?? "")-\(paper.blocks.count)-\(paper.title)"
    }

    nonisolated private static func hasCoverSource(paper: Paper, paperDirectory: URL) -> Bool {
        let fm = FileManager.default
        if let coverPath = paper.coverImagePath, !coverPath.isEmpty {
            let url = paperDirectory.appendingPathComponent(coverPath)
            if fm.fileExists(atPath: url.path) {
                return true
            }
        }
        let pdfURL = paperDirectory.appendingPathComponent("original.pdf")
        return fm.fileExists(atPath: pdfURL.path)
    }

    nonisolated private static func buildPayload(paper: Paper, paperDirectory: URL) -> GeneratedCoverPayload {
        let coverImage = loadOrGenerateCover(paper: paper, paperDirectory: paperDirectory)
        let hero = selectHeroFigure(for: paper, paperDirectory: paperDirectory)
        let dominantColor = extractDominantColor(from: coverImage)
            ?? extractDominantColor(from: hero.image)
        let metrics = computeMetrics(for: paper, paperDirectory: paperDirectory)

        return GeneratedCoverPayload(
            coverImage: coverImage,
            heroFigureImage: hero.image,
            heroFigureCaption: hero.caption,
            dominantColor: dominantColor,
            metrics: metrics
        )
    }

    // MARK: - Cover Generation & Disk Cache

    nonisolated private static func loadOrGenerateCover(paper: Paper, paperDirectory: URL) -> UIImage? {
        let fm = FileManager.default
        let coverCacheURL = paperDirectory.appendingPathComponent("cover.jpg")
        let sourceURL = resolveCoverSourceURL(paper: paper, paperDirectory: paperDirectory)

        if fm.fileExists(atPath: coverCacheURL.path),
           let cachedImage = UIImage(contentsOfFile: coverCacheURL.path) {
            if let sourceURL, isCache(coverCacheURL, fresherThan: sourceURL) {
                return cachedImage
            }
            if sourceURL == nil {
                return cachedImage
            }
        }

        guard let rendered = renderCoverImage(paper: paper, paperDirectory: paperDirectory) else {
            return nil
        }

        if let jpegData = rendered.jpegData(compressionQuality: 0.86) {
            try? jpegData.write(to: coverCacheURL, options: .atomic)
        }
        return rendered
    }

    nonisolated private static func resolveCoverSourceURL(paper: Paper, paperDirectory: URL) -> URL? {
        let fm = FileManager.default
        if let coverPath = paper.coverImagePath, !coverPath.isEmpty {
            let url = paperDirectory.appendingPathComponent(coverPath)
            if fm.fileExists(atPath: url.path) {
                return url
            }
        }
        let pdfURL = paperDirectory.appendingPathComponent("original.pdf")
        if fm.fileExists(atPath: pdfURL.path) {
            return pdfURL
        }
        return nil
    }

    nonisolated private static func isCache(_ cacheURL: URL, fresherThan sourceURL: URL) -> Bool {
        guard let cacheDate = (try? cacheURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              let sourceDate = (try? sourceURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
            return true
        }
        return cacheDate >= sourceDate
    }

    nonisolated private static func renderCoverImage(paper: Paper, paperDirectory: URL) -> UIImage? {
        let targetHeight: CGFloat = 600
        let fm = FileManager.default

        // 1. Explicit EPUB / paper cover image
        if let coverPath = paper.coverImagePath, !coverPath.isEmpty {
            let imageURL = paperDirectory.appendingPathComponent(coverPath)
            if fm.fileExists(atPath: imageURL.path),
               let sourceImage = downsampleImage(at: imageURL, maxPixelDimension: 900) ?? UIImage(contentsOfFile: imageURL.path) {
                return resizeCoverImage(sourceImage, targetHeight: targetHeight, fallbackAspect: 0.75)
            }
        }

        // 2. Render PDF page 1 on white background; fall back to a typographic cover if page 1 is nearly blank (e.g. a half-title).
        let pdfURL = paperDirectory.appendingPathComponent("original.pdf")
        if fm.fileExists(atPath: pdfURL.path),
           let pdfDoc = PDFDocument(url: pdfURL),
           let firstPage = pdfDoc.page(at: 0) {
            let rendered = renderPDFCover(page: firstPage, targetHeight: targetHeight)
            return Self.isMostlyBlank(rendered) ? nil : rendered
        }

        return nil
    }

    nonisolated private static func isMostlyBlank(_ image: UIImage) -> Bool {
        guard let cgImage = image.cgImage else { return false }
        let sampleW = 32, sampleH = 44
        var pixels = [UInt8](repeating: 255, count: sampleW * sampleH * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
        var nearWhite = 0
        let total = sampleW * sampleH
        for i in 0..<total {
            let base = i * 4
            if pixels[base] >= 242 && pixels[base + 1] >= 242 && pixels[base + 2] >= 242 {
                nearWhite += 1
            }
        }
        return Double(nearWhite) / Double(total) >= 0.985
    }

    nonisolated private static func resizeCoverImage(
        _ image: UIImage,
        targetHeight: CGFloat,
        fallbackAspect: CGFloat
    ) -> UIImage {
        let size = image.size
        let aspect: CGFloat
        if size.width > 0, size.height > 0 {
            aspect = min(max(size.width / size.height, 0.5), 1.4)
        } else {
            aspect = fallbackAspect
        }

        let targetSize: CGSize
        if aspect > 1.0 {
            let width = min(targetHeight * aspect, 760)
            targetSize = CGSize(width: round(width), height: round(width / aspect))
        } else {
            targetSize = CGSize(width: round(targetHeight * aspect), height: round(targetHeight))
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    nonisolated private static func renderPDFCover(page: PDFPage, targetHeight: CGFloat) -> UIImage {
        let cropBounds = page.bounds(for: .cropBox)
        let mediaBounds = page.bounds(for: .mediaBox)
        let rawBounds = (cropBounds.width > 10 && cropBounds.height > 10) ? cropBounds : mediaBounds

        let rotation = ((page.rotation % 360) + 360) % 360
        let rotatedSize: CGSize
        if rotation == 90 || rotation == 270 {
            rotatedSize = CGSize(width: rawBounds.height, height: rawBounds.width)
        } else {
            rotatedSize = rawBounds.size
        }

        let aspect = (rotatedSize.width > 0 && rotatedSize.height > 0)
            ? (rotatedSize.width / rotatedSize.height)
            : (8.5 / 11.0)

        let targetSize: CGSize
        if aspect > 1.0 {
            let width = min(targetHeight * aspect, 760)
            targetSize = CGSize(width: round(width), height: round(width / aspect))
        } else {
            targetSize = CGSize(width: round(targetHeight * aspect), height: round(targetHeight))
        }

        let thumbnail = page.thumbnail(of: targetSize, for: .cropBox)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            thumbnail.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    // MARK: - Hero Figure Selection

    nonisolated private static func selectHeroFigure(
        for paper: Paper,
        paperDirectory: URL
    ) -> (image: UIImage?, caption: String?) {
        struct Candidate {
            let url: URL
            let area: Int
            let caption: String?
        }

        var candidates: [Candidate] = []
        let fm = FileManager.default

        for block in paper.blocks {
            guard case .figure(let figure) = block.kind else { continue }
            let captionText: String? = {
                let label = figure.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let body = figure.caption.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty && !body.isEmpty {
                    return "\(label): \(body)"
                }
                if !body.isEmpty { return body }
                return label.isEmpty ? nil : label
            }()

            for relPath in figure.imagePaths {
                let url = paperDirectory.appendingPathComponent(relPath)
                guard fm.fileExists(atPath: url.path),
                      let dims = rasterImageDimensions(at: url) else {
                    continue
                }
                let maxDim = max(dims.width, dims.height)
                let minDim = min(dims.width, dims.height)
                guard maxDim >= 200, minDim >= 100 else { continue }
                let ratio = Double(maxDim) / Double(max(1, minDim))
                guard ratio <= 6.0 else { continue }

                candidates.append(Candidate(url: url, area: dims.width * dims.height, caption: captionText))
            }
        }

        guard let maxArea = candidates.map(\.area).max() else {
            return (nil, nil)
        }

        let threshold = Int(Double(maxArea) * 0.85)
        guard let chosen = candidates.first(where: { $0.area >= threshold }) ?? candidates.first else {
            return (nil, nil)
        }

        let image = downsampleImage(at: chosen.url, maxPixelDimension: 960)
            ?? UIImage(contentsOfFile: chosen.url.path)
        return (image, chosen.caption)
    }

    nonisolated private static func rasterImageDimensions(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return nil
        }
        return (width, height)
    }

    nonisolated private static func downsampleImage(at url: URL, maxPixelDimension: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    // MARK: - Dominant Color Extraction

    nonisolated private static func extractDominantColor(from image: UIImage?) -> CoverColor? {
        guard let cgImage = image?.cgImage else { return nil }

        let size = 32
        let bytesPerPixel = 4
        let bytesPerRow = size * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: size * bytesPerRow)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: &pixels,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        let bucketCount = 12
        var bucketWeights = [Double](repeating: 0, count: bucketCount)
        var bucketR = [Double](repeating: 0, count: bucketCount)
        var bucketG = [Double](repeating: 0, count: bucketCount)
        var bucketB = [Double](repeating: 0, count: bucketCount)

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[i + 3]) / 255.0
            guard alpha > 0.25 else { continue }

            let r = Double(pixels[i]) / 255.0 / alpha
            let g = Double(pixels[i + 1]) / 255.0 / alpha
            let b = Double(pixels[i + 2]) / 255.0 / alpha

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let delta = maxC - minC
            let luminance = (maxC + minC) * 0.5

            // Skip white/near-white paper background and black/near-black ink.
            if minC > 0.86 || maxC < 0.14 || luminance > 0.90 || luminance < 0.10 {
                continue
            }

            let saturation = maxC > 0 ? (delta / maxC) : 0
            guard saturation > 0.16 else { continue }

            var hue: Double = 0
            if delta > 0 {
                if maxC == r {
                    hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
                } else if maxC == g {
                    hue = ((b - r) / delta) + 2
                } else {
                    hue = ((r - g) / delta) + 4
                }
                hue /= 6.0
                if hue < 0 { hue += 1.0 }
            }

            let bucket = min(bucketCount - 1, max(0, Int(hue * Double(bucketCount))))
            let midLumBonus = 1.0 - abs(luminance - 0.5)
            let weight = saturation * saturation * (0.4 + midLumBonus)

            bucketWeights[bucket] += weight
            bucketR[bucket] += r * weight
            bucketG[bucket] += g * weight
            bucketB[bucket] += b * weight
        }

        guard let bestBucket = bucketWeights.indices.max(by: { bucketWeights[$0] < bucketWeights[$1] }),
              bucketWeights[bestBucket] > 0.35 else {
            return nil
        }

        let w = bucketWeights[bestBucket]
        return CoverColor(
            red: min(max(bucketR[bestBucket] / w, 0), 1),
            green: min(max(bucketG[bestBucket] / w, 0), 1),
            blue: min(max(bucketB[bestBucket] / w, 0), 1)
        )
    }

    // MARK: - Paper Metrics

    nonisolated private static func computeMetrics(for paper: Paper, paperDirectory: URL) -> PaperMetrics {
        var abstractParts: [String] = []
        var firstLongParagraph: String?
        var topHeadingCount = 0
        var anyHeadingCount = 0
        var figureCount = 0
        var maxPageIndex: Int?
        var wordCount = 0

        for block in paper.blocks {
            if let page = block.pageIndex {
                maxPageIndex = max(maxPageIndex ?? page, page)
            }

            switch block.kind {
            case .heading(let level, _, let text):
                anyHeadingCount += 1
                if level == 1 {
                    topHeadingCount += 1
                }
                if block.role != .references && block.role != .appendix {
                    wordCount += countWords(text)
                }
            case .paragraph(let inlines):
                let text = inlines.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                if block.role == .abstract && !text.isEmpty {
                    abstractParts.append(text)
                } else if firstLongParagraph == nil, block.role == .body, text.count >= 80 {
                    firstLongParagraph = text
                }
                if block.role != .references && block.role != .appendix {
                    wordCount += countWords(text)
                }
            case .list(_, let items):
                if block.role != .references && block.role != .appendix {
                    for item in items {
                        wordCount += countWords(item.displayText)
                    }
                }
            case .figure(let figure):
                figureCount += 1
                wordCount += countWords(figure.caption.displayText)
            case .table(let table):
                wordCount += countWords(table.caption.displayText)
            case .code(let caption, _):
                if let caption {
                    wordCount += countWords(caption.displayText)
                }
            case .equation, .reference:
                break
            }
        }

        let rawAbstract = abstractParts.isEmpty ? firstLongParagraph : abstractParts.joined(separator: " ")
        let abstractExcerpt: String? = rawAbstract.flatMap { raw in
            let normalized = raw.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { return nil }
            if normalized.count <= 420 { return normalized }
            let clipped = String(normalized.prefix(420))
            if let lastSpace = clipped.lastIndex(of: " ") {
                return String(clipped[..<lastSpace]) + "…"
            }
            return clipped + "…"
        }

        let pdfURL = paperDirectory.appendingPathComponent("original.pdf")
        let pdfPages: Int? = FileManager.default.fileExists(atPath: pdfURL.path)
            ? PDFDocument(url: pdfURL)?.pageCount
            : nil
        let pageCount = pdfPages ?? maxPageIndex.map { $0 + 1 }

        let sectionCount = topHeadingCount > 0 ? topHeadingCount : anyHeadingCount
        let estimatedMinutes = wordCount > 0 ? max(1, Int((Double(wordCount) / 160.0).rounded())) : 0

        return PaperMetrics(
            abstractExcerpt: abstractExcerpt,
            sectionCount: sectionCount,
            figureCount: figureCount,
            pageCount: pageCount,
            estimatedMinutes: estimatedMinutes
        )
    }

    nonisolated private static func countWords(_ text: String) -> Int {
        text.split { $0.isWhitespace || $0.isNewline }.count
    }
}

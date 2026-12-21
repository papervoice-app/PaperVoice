import EquationRecovery
import Foundation
import OSLog

private let recognizerLog = Logger(subsystem: "local.papervoice.app", category: "mineru")

enum MinerUError: LocalizedError {
    case modelNotInstalled
    case unsupportedInSimulator
    case unreadableImage

    var errorDescription: String? {
        switch self {
        case .modelNotInstalled: "The equation model is not installed."
        case .unsupportedInSimulator: "On-device equation reading does not run in the iOS Simulator."
        case .unreadableImage: "The equation image could not be read."
        }
    }
}

#if targetEnvironment(simulator)

/// MLX does not run in the iOS Simulator. Reports a failure (not "no equation"), so nothing is recorded as tried.
actor MinerUEquationRecognizer: EquationRecognizer {
    static let shared = MinerUEquationRecognizer()
    nonisolated let id = EquationBackend.onDevice.recognizerID

    func latex(forEquationImage png: Data, pdfText: String?) async throws -> String? {
        throw MinerUError.unsupportedInSimulator
    }

    func unload() {}
}

#else

import CoreGraphics
import CoreImage
import ImageIO
import MLX
import MLXLMCommon
import MLXVLM
import Tokenizers
import UIKit

/// Runs the active on-device MLX VLM (`GLM-OCR`, `Uzhi-OCR Luma 3.1`, or legacy `MinerU2.5-Pro`) on one equation
/// image at a time.
///
/// One shared instance. The model loads on the first call, automatically reloads when the selected model folder
/// changes, unloads on a memory warning and after `idleSeconds` without calls, and loads again when needed.
actor MinerUEquationRecognizer: EquationRecognizer {
    static let shared = MinerUEquationRecognizer()

    private let overrideDirectory: URL?
    private let overrideModel: OnDeviceEquationModel?

    nonisolated var id: String {
        overrideModel?.recognizerID ?? EquationBackend.onDevice.recognizerID
    }

    /// How long the model stays in memory after the last equation.
    static let idleSeconds: Double = 120
    /// PDF equation crops are rendered at 3x (216 dpi). A nil override uses the active model's `targetDPI`.
    var sourceDPI: Double = 216
    var targetDPIOverride: Double?
    /// Uniform white border added around equation crops so tightly cropped symbols are not distorted by resizing.
    static let defaultPaddingPixels: CGFloat = 16
    /// Minimum short-side edge before entering the vision processor.
    static let minimumEdge: CGFloat = 28
    static let maxTokens = 1024

    private var container: ModelContainer?
    private var loadedDirectory: URL?
    private var loadedModel: OnDeviceEquationModel?
    private var loading: Task<(ModelContainer, URL, OnDeviceEquationModel), Error>?
    private var inFlight = 0
    private var idleTask: Task<Void, Never>?
    private var memoryObserver: NSObjectProtocol?

    init(modelDirectory: URL? = nil, model: OnDeviceEquationModel? = nil) {
        self.overrideDirectory = modelDirectory
        self.overrideModel = model
    }

    func setSourceDPI(_ dpi: Double) { sourceDPI = dpi }

    var isLoaded: Bool { container != nil }

    // MARK: - EquationRecognizer

    func latex(forEquationImage png: Data, pdfText: String?) async throws -> String? {
        inFlight += 1
        idleTask?.cancel()
        defer {
            inFlight -= 1
            scheduleIdleUnload()
        }
        let (container, model) = try await loadedContainer()
        let targetDPI = targetDPIOverride ?? model.targetDPI
        guard let image = Self.prepare(png, sourceDPI: sourceDPI, targetDPI: targetDPI, padding: model.paddingPixels) else {
            throw MinerUError.unreadableImage
        }
        let systemPrompt = model.systemPrompt
        let formulaPrompt = model.formulaPrompt
        let raw: String = try await container.perform { context in
            // CGImage-backed CIImage is not Sendable, so it is built inside the isolated closure.
            var chat: [Chat.Message] = []
            if let systemPrompt { chat.append(.system(systemPrompt)) }
            chat.append(.user(formulaPrompt, images: [.ciImage(CIImage(cgImage: image.cgImage))]))
            let input = try await context.processor.prepare(input: UserInput(chat: chat))
            var tokens: [Int] = []
            let parameters = GenerateParameters(maxTokens: Self.maxTokens, temperature: 0)
            _ = try MLXLMCommon.generate(input: input, parameters: parameters, context: context) {
                tokens = $0
                return tokens.count >= Self.maxTokens ? .stop : .more
            }
            return context.tokenizer.decode(tokenIds: tokens)
        }
        return MinerUFormulaCleanup.clean(raw)
    }

    // MARK: - Lifetime

    private func resolveSelection() async -> (URL, OnDeviceEquationModel)? {
        if let overrideDirectory {
            guard let model = overrideModel ?? OnDeviceEquationModel.detect(in: overrideDirectory),
                  MinerUModelLayout.isValid(overrideDirectory) else { return nil }
            return (overrideDirectory, model)
        }
        return await MainActor.run {
            guard let active = ModelStore.shared.activeEntry else { return nil }
            return (active.directory, active.model)
        }
    }

    private func loadedContainer() async throws -> (ModelContainer, OnDeviceEquationModel) {
        guard let (directory, model) = await resolveSelection() else {
            throw MinerUError.modelNotInstalled
        }
        if let container, loadedDirectory == directory, let loadedModel {
            return (container, loadedModel)
        }
        // Selected model changed: drop the old weights before loading the new ones.
        if container != nil { unload() }
        if let loading {
            let (loaded, dir, loadedKind) = try await loading.value
            if dir == directory { return (loaded, loadedKind) }
        }
        guard OnDeviceEquationModel.isValidModelDirectory(directory) else { throw MinerUError.modelNotInstalled }
        observeMemoryWarnings()
        let task = Task { () -> (ModelContainer, URL, OnDeviceEquationModel) in
            // Keep MLX's buffer cache small: the phone has no room to hoard freed buffers.
            Memory.cacheLimit = 128 * 1_000_000
            let loaded = try await VLMModelFactory.shared.loadContainer(from: directory, using: HFTokenizerLoader())
            return (loaded, directory, model)
        }
        loading = task
        defer { loading = nil }
        let (loaded, dir, loadedKind) = try await task.value
        container = loaded
        loadedDirectory = dir
        loadedModel = loadedKind
        recognizerLog.info("equation model loaded: \(loadedKind.displayName, privacy: .public)")
        return (loaded, loadedKind)
    }

    /// Frees the model. Safe to call at any time; a running recognition keeps its own reference until it ends.
    func unload() {
        idleTask?.cancel()
        idleTask = nil
        guard container != nil else { return }
        container = nil
        loadedDirectory = nil
        loadedModel = nil
        Memory.clearCache()
        recognizerLog.info("equation model unloaded")
    }

    private func scheduleIdleUnload() {
        guard inFlight == 0 else { return }
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleSeconds))
            guard !Task.isCancelled else { return }
            await self?.unloadIfIdle()
        }
    }

    private func unloadIfIdle() {
        if inFlight == 0 { unload() }
    }

    private func observeMemoryWarnings() {
        guard memoryObserver == nil else { return }
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { _ in
            Task { await MinerUEquationRecognizer.shared.unload() }
        }
    }

    // MARK: - Image preparation

    /// A CGImage that may cross isolation boundaries (CGImage itself is immutable).
    struct PreparedImage: @unchecked Sendable { let cgImage: CGImage }

    /// Decodes the PNG, scales it from `sourceDPI` down to `targetDPI` (never up), flattens transparency onto white,
    /// adds a uniform white border (`padding`) to avoid tight-crop instability, and ensures the short side is at
    /// least `minimumEdge`.
    static func prepare(_ png: Data, sourceDPI: Double, targetDPI: Double, padding: CGFloat = defaultPaddingPixels) -> PreparedImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let original = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = Double(original.width), height = Double(original.height)
        guard width > 0, height > 0 else { return nil }
        var scale = min(1, targetDPI / max(sourceDPI, 1))
        let pad = max(0, Double(padding))
        let contentW = max(1, (width * scale).rounded())
        let contentH = max(1, (height * scale).rounded())
        if min(contentW, contentH) + 2 * pad < Double(minimumEdge) {
            scale = max(scale, (Double(minimumEdge) - 2 * pad) / min(width, height))
        }
        let drawW = max(1, (width * scale).rounded())
        let drawH = max(1, (height * scale).rounded())
        let canvasW = max(Int(minimumEdge), Int(drawW + 2 * pad))
        let canvasH = max(Int(minimumEdge), Int(drawH + 2 * pad))
        let originX = (Double(canvasW) - drawW) / 2
        let originY = (Double(canvasH) - drawH) / 2
        guard let context = CGContext(data: nil, width: canvasW, height: canvasH, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))
        context.interpolationQuality = .high
        context.draw(original, in: CGRect(x: originX, y: originY, width: drawW, height: drawH))
        return context.makeImage().map(PreparedImage.init)
    }
}

// MARK: - Tokenizer

/// swift-transformers tokenizer behind MLXLMCommon's `Tokenizer`. The same code `#huggingFaceTokenizerLoader()` expands
/// to, written out so the build needs no macro trust.
private struct HFTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        HFTokenizerBridge(try await AutoTokenizer.from(modelFolder: directory))
    }
}

private struct HFTokenizerBridge: MLXLMCommon.Tokenizer {
    private let upstream: any Tokenizers.Tokenizer

    init(_ upstream: any Tokenizers.Tokenizer) { self.upstream = upstream }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}

#endif

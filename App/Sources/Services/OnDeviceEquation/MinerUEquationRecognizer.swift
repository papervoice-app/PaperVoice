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

/// MinerU2.5-Pro (Qwen2-VL, 1.2B, 4-bit) reading one equation image at a time through MLX.
///
/// One shared instance. The model loads on the first call, unloads on a memory warning and after
/// `idleSeconds` without calls, and loads again when needed. Prompt and decoding follow `mineru-vl-utils`:
/// system "You are a helpful assistant.", the image, then "\nFormula Recognition:", greedy.
actor MinerUEquationRecognizer: EquationRecognizer {
    static let shared = MinerUEquationRecognizer()

    nonisolated let id = EquationBackend.onDevice.recognizerID

    /// How long the model stays in memory after the last equation.
    static let idleSeconds: Double = 120
    /// PDF equation crops are rendered at 3x (216 dpi). About 144 dpi read as well in the spike and halves peak memory.
    var sourceDPI: Double = 216
    static let targetDPI: Double = 144
    static let formulaPrompt = "\nFormula Recognition:"
    static let systemPrompt = "You are a helpful assistant."
    /// mineru-vl-utils upscales any image whose short side is under 28 px.
    static let minimumEdge: CGFloat = 28
    static let maxTokens = 1024

    private let modelDirectory: URL
    private var container: ModelContainer?
    private var loading: Task<ModelContainer, Error>?
    private var inFlight = 0
    private var idleTask: Task<Void, Never>?
    private var memoryObserver: NSObjectProtocol?

    init(modelDirectory: URL = ModelStore.modelDirectory) {
        self.modelDirectory = modelDirectory
    }

    func setSourceDPI(_ dpi: Double) { sourceDPI = dpi }

    var isLoaded: Bool { container != nil }

    // MARK: - EquationRecognizer

    func latex(forEquationImage png: Data, pdfText: String?) async throws -> String? {
        guard let image = Self.prepare(png, sourceDPI: sourceDPI, targetDPI: Self.targetDPI) else { throw MinerUError.unreadableImage }
        inFlight += 1
        idleTask?.cancel()
        defer {
            inFlight -= 1
            scheduleIdleUnload()
        }
        let container = try await loadedContainer()
        let raw: String = try await container.perform { context in
            // CGImage-backed CIImage is not Sendable, so it is built inside the isolated closure.
            let chat: [Chat.Message] = [
                .system(Self.systemPrompt),
                .user(Self.formulaPrompt, images: [.ciImage(CIImage(cgImage: image.cgImage))]),
            ]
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

    private func loadedContainer() async throws -> ModelContainer {
        if let container { return container }
        if let loading { return try await loading.value }
        guard MinerUModelLayout.isValid(modelDirectory) else { throw MinerUError.modelNotInstalled }
        observeMemoryWarnings()
        let directory = modelDirectory
        let task = Task { () -> ModelContainer in
            // Keep MLX's buffer cache small: the phone has no room to hoard freed buffers.
            Memory.cacheLimit = 128 * 1_000_000
            return try await VLMModelFactory.shared.loadContainer(from: directory, using: HFTokenizerLoader())
        }
        loading = task
        defer { loading = nil }
        let loaded = try await task.value
        container = loaded
        recognizerLog.info("equation model loaded")
        return loaded
    }

    /// Frees the model. Safe to call at any time; a running recognition keeps its own reference until it ends.
    func unload() {
        idleTask?.cancel()
        idleTask = nil
        guard container != nil else { return }
        container = nil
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

    /// Decodes the PNG, scales it from `sourceDPI` down to `targetDPI` (never up), and makes sure the short side is at
    /// least 28 px. Flattens transparency onto white.
    static func prepare(_ png: Data, sourceDPI: Double, targetDPI: Double) -> PreparedImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let original = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = Double(original.width), height = Double(original.height)
        guard width > 0, height > 0 else { return nil }
        var scale = min(1, targetDPI / max(sourceDPI, 1))
        if min(width, height) * scale < Double(minimumEdge) { scale = Double(minimumEdge) / min(width, height) }
        let w = max(1, Int((width * scale).rounded())), h = max(1, Int((height * scale).rounded()))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.interpolationQuality = .high
        context.draw(original, in: CGRect(x: 0, y: 0, width: w, height: h))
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

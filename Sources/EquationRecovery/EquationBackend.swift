import Foundation

/// Which recognizer reads equations. The raw value of `recognizerID` is what ends up in
/// `Equation.latexSource` and `Equation.latexAttempts`.
public enum EquationBackend: String, Codable, CaseIterable, Sendable {
    /// MinerU2.5-Pro running on this device.
    case onDevice
    /// Gemini over the network.
    case gemini

    /// Stable id recorded with each recovered equation. Matches `EquationRecognizer.id` of the backend.
    public var recognizerID: String {
        switch self {
        case .onDevice: "mineru"
        case .gemini: "gemini"
        }
    }

    /// What the reader setting shows: the user's pick, or the default. The default is on-device when the model is
    /// installed, otherwise Gemini when a key is stored, otherwise on-device (so the setting points at the model to install).
    public static func effective(preference: EquationBackend?, onDeviceModelInstalled: Bool, geminiKeyStored: Bool) -> EquationBackend {
        if let preference { return preference }
        if onDeviceModelInstalled { return .onDevice }
        return geminiKeyStored ? .gemini : .onDevice
    }

    /// The backend that can run right now, or nil when the chosen one is not available
    /// (model not installed, or no key).
    public static func resolve(preference: EquationBackend?, onDeviceModelInstalled: Bool, geminiKeyStored: Bool) -> EquationBackend? {
        let chosen = effective(preference: preference, onDeviceModelInstalled: onDeviceModelInstalled, geminiKeyStored: geminiKeyStored)
        switch chosen {
        case .onDevice: return onDeviceModelInstalled ? .onDevice : nil
        case .gemini: return geminiKeyStored ? .gemini : nil
        }
    }
}

/// Supported on-device MLX vision-language models for equation image -> LaTeX.
/// All three architectures are natively implemented in `mlx-swift-lm` (`MLXVLM`).
public enum OnDeviceEquationModel: String, Codable, CaseIterable, Sendable {
    /// `zai-org/GLM-OCR` (`glm_ocr`). Best verified model for cropped equation images in the feasibility study.
    case glmOCR
    /// `Uzhi-AI/Uzhi-OCR-Luma-3.1` (`qwen3_5`, 0.85B BF16, Apache 2.0). #1 on OmniDocBench v1.6 (98.81 formula CDM).
    case uzhiLuma
    /// Legacy `MinerU2.5-Pro` (`qwen2_vl`, 1.2B 4-bit). Kept for existing installations.
    case mineru

    /// Default selection order when more than one valid model is installed and the user has not chosen one.
    /// Prefers `glmOCR` for cropped equations (pre-quantized 4-bit/8-bit MLX, verified 0/100 collisions).
    public static let preferenceOrder: [OnDeviceEquationModel] = [.glmOCR, .uzhiLuma, .mineru]

    /// Hugging Face `config.json` `model_type` string used for architecture detection.
    public var modelType: String {
        switch self {
        case .glmOCR: "glm_ocr"
        case .uzhiLuma: "qwen3_5"
        case .mineru: "qwen2_vl"
        }
    }

    /// Stable id recorded in `Equation.latexSource` and `Equation.latexAttempts`.
    /// Upgrading to a newer model automatically retries equations a weaker model rejected.
    public var recognizerID: String {
        switch self {
        case .glmOCR: "glm-ocr"
        case .uzhiLuma: "uzhi-luma-3.1"
        case .mineru: "mineru"
        }
    }

    public var displayName: String {
        switch self {
        case .glmOCR: "GLM-OCR"
        case .uzhiLuma: "Uzhi-OCR Luma 3.1"
        case .mineru: "MinerU2.5-Pro"
        }
    }

    public var defaultFolderName: String {
        switch self {
        case .glmOCR: "GLM-OCR-4bit"
        case .uzhiLuma: "Uzhi-OCR-Luma-3.1"
        case .mineru: MinerUModelLayout.folderName
        }
    }

    public var huggingFaceID: String {
        switch self {
        case .glmOCR: "mlx-community/GLM-OCR-4bit"
        case .uzhiLuma: "Uzhi-AI/Uzhi-OCR-Luma-3.1"
        case .mineru: "MinerU2.5-Pro-4bit"
        }
    }

    public var approximateSize: String {
        switch self {
        case .glmOCR: "1.25 GB (4-bit) or 1.58 GB (8-bit)"
        case .uzhiLuma: "1.7 GB (BF16)"
        case .mineru: "640 MB (4-bit)"
        }
    }

    public var memoryNote: String {
        switch self {
        case .glmOCR: "about 1.6 GB"
        case .uzhiLuma: "about 2.2 GB"
        case .mineru: "about 1 GB"
        }
    }

    /// Optional system prompt required by the model's chat template.
    public var systemPrompt: String? {
        switch self {
        case .glmOCR, .uzhiLuma: nil
        case .mineru: "You are a helpful assistant."
        }
    }

    /// Exact task prompt for cropped single-equation recognition.
    public var formulaPrompt: String {
        switch self {
        case .glmOCR:
            "Formula Recognition:"
        case .uzhiLuma:
            """
            Recognize and transcribe every mathematical expression in the image as LaTeX. Directly output the formula content.

            Rules:
            1. Preserve every visible symbol, operator, delimiter, superscript, subscript, accent, matrix row, alignment, and line break without translation, paraphrasing, correction, completion, or omission.
            2. Wrap each standalone or display expression as `$$ ... $$`.
            3. If multiple standalone expressions are visible, output one `$$ ... $$` block per expression in natural reading order, separated by a single line break.
            4. Use one decoded backslash for a LaTeX command and two decoded backslashes for a LaTeX row break. JSON serialization may escape these backslashes on disk, but the decoded target must retain valid LaTeX semantics.
            5. Output formula content only. Do not output prose, explanations, translations, Markdown code fences, HTML, document-level table markup, or JSON.
            """
        case .mineru:
            "\nFormula Recognition:"
        }
    }

    /// Files to fetch directly from Hugging Face for one-tap in-app installation.
    public struct DownloadFile: Sendable, Equatable {
        public let filename: String
        public let expectedBytes: Int64
        public let sha256: String?

        public init(filename: String, expectedBytes: Int64, sha256: String? = nil) {
            self.filename = filename
            self.expectedBytes = expectedBytes
            self.sha256 = sha256
        }
    }

    /// Verified Hugging Face files for direct in-app download (empty for legacy MinerU).
    public var downloadFiles: [DownloadFile] {
        switch self {
        case .glmOCR:
            [
                DownloadFile(filename: "config.json", expectedBytes: 2_080),
                DownloadFile(filename: "generation_config.json", expectedBytes: 165),
                DownloadFile(filename: "preprocessor_config.json", expectedBytes: 367),
                DownloadFile(filename: "processor_config.json", expectedBytes: 597),
                DownloadFile(filename: "tokenizer.json", expectedBytes: 6_838_609),
                DownloadFile(filename: "tokenizer_config.json", expectedBytes: 1_066),
                DownloadFile(filename: "model.safetensors.index.json", expectedBytes: 55_990),
                DownloadFile(filename: "model.safetensors", expectedBytes: 1_247_191_941),
            ]
        case .uzhiLuma:
            [
                DownloadFile(
                    filename: "config.json",
                    expectedBytes: 2_486,
                    sha256: "fd17d11b743352d8a45d90fda49ed6e83dcf43e10100478cd9f703d841d65d5c"
                ),
                DownloadFile(
                    filename: "generation_config.json",
                    expectedBytes: 125,
                    sha256: "32adfa185e39bfd1ef206110d82574529a0c675ed8a682027a0bab8ce1ccbd01"
                ),
                DownloadFile(
                    filename: "preprocessor_config.json",
                    expectedBytes: 390,
                    sha256: "27225450ac9c6529872ee1924fcb0962ff5634834f817040f444118116f4e516"
                ),
                DownloadFile(filename: "tokenizer.json", expectedBytes: 12_807_982),
                DownloadFile(filename: "tokenizer_config.json", expectedBytes: 16_709),
                DownloadFile(filename: "vocab.json", expectedBytes: 6_722_759),
                DownloadFile(
                    filename: "merges.txt",
                    expectedBytes: 3_353_259,
                    sha256: "a9d356d7bdf1ef4949e3e748e95b8e10ad9d4e2e838eddc38a0a7b6b94d1db8d"
                ),
                DownloadFile(
                    filename: "model.safetensors",
                    expectedBytes: 1_706_030_496,
                    sha256: "7331a900872c7b0a0a2f7c6f709b29c48f96abd12433f37b3572596d29492efb"
                ),
            ]
        case .mineru:
            []
        }
    }

    public var totalDownloadBytes: Int64 {
        downloadFiles.reduce(0) { $0 + $1.expectedBytes }
    }

    /// Target raster DPI before feeding the image processor. Modern sub-1B OCR VLMs keep 216 DPI so tiny
    /// subscripts, negation slashes and root indices remain clear; MinerU stays at 144 DPI to limit memory.
    public var targetDPI: Double {
        switch self {
        case .glmOCR, .uzhiLuma: 216
        case .mineru: 144
        }
    }

    /// Uniform white border added around equation crops to prevent tight-crop instability seen in the
    /// feasibility study (matches the 16 px standardized margin used there).
    public var paddingPixels: CGFloat { 16 }

    /// Detects the model family from `config.json`'s `model_type`. Returns nil when missing or unsupported.
    public static func detect(in directory: URL, fileManager: FileManager = .default) -> OnDeviceEquationModel? {
        let configURL = directory.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let modelType = (json["model_type"] as? String)?.lowercased() else {
            return nil
        }
        return allCases.first { $0.modelType == modelType }
    }

    /// True when `directory` contains the required files and declares a supported `model_type`.
    public static func isValidModelDirectory(_ directory: URL, fileManager: FileManager = .default) -> Bool {
        MinerUModelLayout.isValid(directory, fileManager: fileManager)
            && detect(in: directory, fileManager: fileManager) != nil
    }
}

/// What a usable on-device equation model folder looks like. Checked before a folder is moved into place and before each load.
public enum MinerUModelLayout {
    /// Legacy folder name for MinerU2.5-Pro. Kept for backwards compatibility.
    public static let folderName = "MinerU2.5-Pro-4bit"

    public static func isValid(_ directory: URL, fileManager: FileManager = .default) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return false }
        func size(_ name: String) -> Int {
            ((try? fileManager.attributesOfItem(atPath: directory.appendingPathComponent(name).path))?[.size] as? Int) ?? 0
        }
        guard size("config.json") > 0, size("tokenizer.json") > 0 else { return false }
        return names.contains { $0.hasSuffix(".safetensors") && size($0) > 0 }
    }
}

import EquationRecovery
import Foundation
import GeminiClient
import Observation

enum AnswerEngine: String, Codable, CaseIterable, Sendable {
    case onDevice
    case gemini

    var title: String {
        switch self {
        case .onDevice: "On-device"
        case .gemini: "Gemini"
        }
    }
}

/// User choices for the "Ask about this paper" engine. Stored in UserDefaults (device-local, outside paper
/// folders and the sync folder). The API key lives in the Keychain only.
@Observable
@MainActor
final class GeminiSettings {
    static let shared = GeminiSettings()

    private let defaults: UserDefaults
    private let keychain: KeychainStore

    var engine: AnswerEngine {
        didSet { defaults.set(engine.rawValue, forKey: Keys.engine) }
    }
    var webSearch: Bool {
        didSet { defaults.set(webSearch, forKey: Keys.webSearch) }
    }
    /// Empty means "newest flash" (resolved from the fetched list).
    var selectedModelID: String {
        didSet { defaults.set(selectedModelID, forKey: Keys.model) }
    }
    private(set) var models: [GeminiModelInfo] {
        didSet {
            if let data = try? JSONEncoder().encode(models) { defaults.set(data, forKey: Keys.models) }
        }
    }
    private(set) var hasKey: Bool
    /// Recover equation LaTeX in PDF imports. On by default; it only acts when the chosen reader is available.
    var recoverEquationLaTeX: Bool {
        didSet { defaults.set(recoverEquationLaTeX, forKey: Keys.recoverEquationLaTeX) }
    }
    /// The reader the user picked, or nil while they have not picked one (then `effectiveEquationReader` decides).
    private(set) var equationReaderChoice: EquationBackend? {
        didSet { defaults.set(equationReaderChoice?.rawValue, forKey: Keys.equationReader) }
    }

    /// Sort topics with Gemini. Off until the user turns it on; saving a key is not enough.
    var sortTopicsWithGemini: Bool {
        didSet { defaults.set(sortTopicsWithGemini, forKey: Keys.sortTopics) }
    }

    private enum Keys {
        static let engine = "qa.engine"
        static let webSearch = "qa.gemini.webSearch"
        static let model = "qa.gemini.model"
        static let models = "qa.gemini.models"
        static let recoverEquationLaTeX = "pdf.recoverEquationLaTeX"
        static let equationReader = "pdf.equationReader"
        static let sortTopics = "topics.sortWithGemini"
    }

    init(defaults: UserDefaults = .standard, keychain: KeychainStore = .gemini) {
        self.defaults = defaults
        self.keychain = keychain
        engine = AnswerEngine(rawValue: defaults.string(forKey: Keys.engine) ?? "") ?? .onDevice
        webSearch = defaults.bool(forKey: Keys.webSearch)
        selectedModelID = defaults.string(forKey: Keys.model) ?? ""
        if let data = defaults.data(forKey: Keys.models), let m = try? JSONDecoder().decode([GeminiModelInfo].self, from: data) {
            models = m
        } else {
            models = []
        }
        hasKey = keychain.read() != nil
        recoverEquationLaTeX = defaults.object(forKey: Keys.recoverEquationLaTeX) as? Bool ?? true
        equationReaderChoice = EquationBackend(rawValue: defaults.string(forKey: Keys.equationReader) ?? "")
        sortTopicsWithGemini = defaults.bool(forKey: Keys.sortTopics)
    }

    var apiKey: String? { keychain.read() }

    /// True when Gemini should answer: opted in and a key is stored.
    var isGeminiActive: Bool { engine == .gemini && hasKey }

    /// The key to sort topics with, or nil when the user has not turned that on.
    var topicSortingKey: String? { sortTopicsWithGemini ? apiKey : nil }

    /// The reader shown in settings: the user's pick, else on-device.
    var effectiveEquationReader: EquationBackend {
        EquationBackend.effective(preference: equationReaderChoice)
    }

    func chooseEquationReader(_ reader: EquationBackend) {
        equationReaderChoice = reader
    }

    /// The reader that can run now, or nil when recovery is off or the chosen reader is not available
    /// (on-device model not installed, or no Gemini key).
    var activeEquationBackend: EquationBackend? {
        guard recoverEquationLaTeX else { return nil }
        return EquationBackend.resolve(preference: equationReaderChoice, onDeviceModelInstalled: ModelStore.shared.isInstalled, geminiKeyStored: hasKey)
    }

    /// Stable recognizer ID for the active backend and model (`"glm-ocr"`, `"uzhi-luma-3.1"`, `"mineru"`, or `"gemini"`).
    var activeEquationRecognizerID: String? {
        guard let backend = activeEquationBackend else { return nil }
        switch backend {
        case .onDevice: return ModelStore.shared.installedModel?.recognizerID ?? EquationBackend.onDevice.recognizerID
        case .gemini: return EquationBackend.gemini.recognizerID
        }
    }

    /// True when equation LaTeX should be recovered: the setting is on and the chosen reader is available.
    var isEquationRecoveryActive: Bool { activeEquationBackend != nil }

    @discardableResult
    func saveKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, keychain.save(trimmed) else { return false }
        hasKey = true
        return true
    }

    /// Moves a key dropped into the Import folder as `gemini.key` (for example copied from a Mac with
    /// `devicectl device copy to`) into the Keychain, turns Gemini on, and deletes the file.
    /// An optional second line names the model to use.
    func importKeyFileIfPresent() {
        let url = LibraryStore.importFolderURL.appendingPathComponent("gemini.key")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: url)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = lines.first, !key.isEmpty, saveKey(key) else { return }
        if lines.count > 1, !lines[1].isEmpty {
            selectedModelID = lines[1]
        }
        engine = .gemini
    }

    func removeKey() {
        keychain.delete()
        hasKey = false
        models = []
        selectedModelID = ""
        engine = .onDevice
        // A key added later starts with every Gemini use off again.
        sortTopicsWithGemini = false
        if equationReaderChoice == .gemini { equationReaderChoice = nil }
    }

    func updateModels(_ list: [GeminiModelInfo]) {
        models = list
        if !selectedModelID.isEmpty, !list.contains(where: { $0.id == selectedModelID }) {
            selectedModelID = ""
        }
    }

    /// The model to call: the user's pick, else the newest flash from the fetched list, else the alias fallback.
    var resolvedModel: GeminiModelInfo {
        if let m = models.first(where: { $0.id == selectedModelID }) { return m }
        return GeminiModelCatalog.defaultModel(in: models)
            ?? GeminiModelInfo(id: GeminiModelCatalog.fallbackModelID, displayName: "Gemini Flash (latest)",
                               inputTokenLimit: GeminiModelCatalog.fallbackInputTokenLimit)
    }
}

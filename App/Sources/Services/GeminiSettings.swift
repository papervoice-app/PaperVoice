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
    /// Send equation images from PDF imports to Gemini to recover their LaTeX. On by default; it only acts when a key is stored.
    var recoverEquationLaTeX: Bool {
        didSet { defaults.set(recoverEquationLaTeX, forKey: Keys.recoverEquationLaTeX) }
    }

    private enum Keys {
        static let engine = "qa.engine"
        static let webSearch = "qa.gemini.webSearch"
        static let model = "qa.gemini.model"
        static let models = "qa.gemini.models"
        static let recoverEquationLaTeX = "pdf.recoverEquationLaTeX"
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
    }

    var apiKey: String? { keychain.read() }

    /// True when Gemini should answer: opted in and a key is stored.
    var isGeminiActive: Bool { engine == .gemini && hasKey }

    /// True when equation LaTeX should be recovered: the setting is on and a key is stored.
    var isEquationRecoveryActive: Bool { recoverEquationLaTeX && hasKey }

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

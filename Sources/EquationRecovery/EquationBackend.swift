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

/// What a usable MinerU model folder looks like. Checked before a folder is moved into place and before each load.
public enum MinerUModelLayout {
    /// The folder name the model is installed and imported under.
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

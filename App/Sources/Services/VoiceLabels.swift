import NeuralTTS
import PaperModel

// Display labels that always name the engine behind a voice: "Heart · Kokoro", "Alba · Pocket TTS",
// "Samantha · Apple". Derived from VoiceInfo and the engine choice, not hard-coded per voice.

extension VoiceEngineChoice {
    /// Short engine name used next to a voice name.
    var shortName: String {
        switch self {
        case .kokoro: "Kokoro"
        case .pocket: "Pocket TTS"
        case .apple: "Apple"
        }
    }
}

extension VoiceInfo {
    /// "Heart (US Female)" -> "Heart".
    var baseName: String {
        guard let open = name.firstIndex(of: "(") else { return name }
        let head = name[..<open].trimmingCharacters(in: .whitespaces)
        return head.isEmpty ? name : head
    }

    /// "Heart (US Female)" -> "US Female"; empty when the name has no parenthetical.
    var detail: String {
        guard let open = name.firstIndex(of: "("), let close = name.lastIndex(of: ")"), open < close else { return "" }
        return String(name[name.index(after: open) ..< close]).trimmingCharacters(in: .whitespaces)
    }
}

extension SpeechEngineManager {
    /// The app's default voice: the first Kokoro voice (Heart), since Kokoro is the default engine.
    func isDefaultVoice(engine choice: VoiceEngineChoice, voiceID: String) -> Bool {
        choice == .kokoro && voices(for: .kokoro).first?.id == voiceID
    }

    /// "Heart · Kokoro", with " (Default)" for the default voice.
    func voiceLabel(engine choice: VoiceEngineChoice, voice: VoiceInfo, includeDefault: Bool = true) -> String {
        var text = "\(voice.baseName) · \(choice.shortName)"
        if includeDefault, isDefaultVoice(engine: choice, voiceID: voice.id) { text += " (Default)" }
        return text
    }

    /// One-line description of what an engine is like.
    func engineStatusLine(_ choice: VoiceEngineChoice) -> String {
        switch choice {
        case .kokoro: return "Natural, on-device"
        case .pocket: return "Most natural, experimental"
        case .apple: return "Built in, no download"
        }
    }

    func isDownloaded(_ choice: VoiceEngineChoice) -> Bool {
        if case .ready = state(for: choice) { return true }
        return false
    }

    /// Voice named for the reader banner while Apple speech stands in for a neural engine.
    var appleFallbackVoiceLabel: String {
        let id = selectedVoiceID(for: .apple)
        guard let voice = voices(for: .apple).first(where: { $0.id == id }) ?? voices(for: .apple).first else {
            return "Apple (fallback)"
        }
        return "\(voice.baseName) · Apple (fallback)"
    }
}

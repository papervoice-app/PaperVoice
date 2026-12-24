import Foundation

/// Estimated listening time, rounded to the minute because the estimate is no finer than that.
public enum ListeningTime {
    public static func text(seconds: Double) -> String {
        guard seconds >= 60 else { return "Under 1 min" }
        let minutes = Int((seconds / 60).rounded())
        guard minutes >= 60 else { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
    }
}

/// A section heading as shown in lists and the player. Run-in headings such as "Abstract." keep the
/// full stop they had in the paper, which looks like a mistake on its own.
public enum HeadingTitle {
    public static func display(_ text: String) -> String {
        guard text.hasSuffix("."), !text.hasSuffix("..") else { return text }
        return String(text.dropLast())
    }
}

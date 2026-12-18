import Foundation

/// Turns the cropped image of a displayed PDF equation into LaTeX.
///
/// Backends (Gemini today, an on-device model later) only implement this. Gating, bookkeeping and
/// concurrency live in `EquationRecoveryPipeline`, so a backend never decides whether its answer is trusted.
public protocol EquationRecognizer: Sendable {
    /// Stable identifier stored in `Equation.latexSource` and `Equation.latexAttempts`, e.g. "gemini".
    var id: String { get }
    /// LaTeX of the displayed equation (no `$$`, no `\tag`), or nil when the image is not an equation.
    /// `pdfText` is the PDF's own text layer for the equation. It may be empty or garbage, and backends may ignore it.
    func latex(forEquationImage png: Data, pdfText: String?) async throws -> String?
}

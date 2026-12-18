import EquationRecovery
import Foundation

/// Reads a displayed equation from its image with Gemini. Sends only the cropped PNG, never the PDF text.
public struct GeminiEquationRecognizer: EquationRecognizer {
    public static let recognizerID = "gemini"
    public var id: String { Self.recognizerID }

    private let client: GeminiClient
    private let modelID: String

    public init(client: GeminiClient, modelID: String) {
        self.client = client
        self.modelID = modelID
    }

    static let instructions = """
        You transcribe one displayed mathematical equation from an image into LaTeX.
        Reply with only the LaTeX source of the equation. Do not add $ or $$ delimiters, \\[ \\], \\begin{equation}, \
        \\tag, an equation number, a code fence, or any explanation.
        Use standard LaTeX math commands. Keep every symbol, subscript, superscript and operator you can see.
        If the image does not contain a displayed equation, reply with exactly NONE.
        """

    static let prompt = "Transcribe the equation in this image as LaTeX. Reply with only the LaTeX, or NONE."

    public func latex(forEquationImage png: Data, pdfText: String?) async throws -> String? {
        let answer = try await client.generateText(
            modelID: modelID, instructions: Self.instructions, prompt: Self.prompt, imageData: png
        )
        return LatexSanitizer.clean(answer)
    }
}

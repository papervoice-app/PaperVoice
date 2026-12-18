import EquationRecovery
import Foundation
import Testing
@testable import GeminiClient

// Nested in GeminiClientTests so it shares that suite's serialization: MockURLProtocol.handler is global.
extension GeminiClientTests {
@Suite("GeminiEquationRecognizer")
struct GeminiEquationRecognizerTests {
    private func reply(_ text: String) -> Data {
        let obj: [String: Any] = ["candidates": [["content": ["parts": [["text": text]]]]]]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    private func recognizer() -> GeminiEquationRecognizer {
        GeminiEquationRecognizer(client: GeminiClient(apiKey: "test-key", session: mockSession()), modelID: "gemini-test")
    }

    @Test func sendsPNGInlineWithStrictPromptAndKeyInHeader() async throws {
        MockURLProtocol.handler = { [reply] _ in (200, reply("a = b")) }
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let out = try await recognizer().latex(forEquationImage: png, pdfText: "garbled pdf text")
        #expect(out == "a = b")

        let req = try #require(MockURLProtocol.lastRequest)
        #expect(req.url?.absoluteString.contains("models/gemini-test:generateContent") == true)
        #expect(req.url?.absoluteString.contains("test-key") == false)
        #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "test-key")

        let body = try #require(MockURLProtocol.lastBody)
        let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let parts = try #require((((root["contents"] as? [[String: Any]])?.first)?["parts"]) as? [[String: Any]])
        let inline = try #require(parts.compactMap { $0["inline_data"] as? [String: String] }.first)
        #expect(inline["mime_type"] == "image/png")
        #expect(inline["data"] == png.base64EncodedString())
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains("NONE"))
        #expect(text.contains("tag"))
        // The PDF text layer is not sent.
        #expect(!text.contains("garbled pdf text"))
    }

    @Test func noneAndFencedAnswersAreNormalized() async throws {
        MockURLProtocol.handler = { [reply] _ in (200, reply("NONE")) }
        #expect(try await recognizer().latex(forEquationImage: Data([1]), pdfText: nil) == nil)
        MockURLProtocol.handler = { [reply] _ in (200, reply("```latex\n$$x^2$$\n```")) }
        #expect(try await recognizer().latex(forEquationImage: Data([1]), pdfText: nil) == "x^2")
    }

    @Test func httpErrorsThrow() async {
        MockURLProtocol.handler = { _ in (401, Data(#"{"error":{"message":"bad key"}}"#.utf8)) }
        await #expect(throws: GeminiError.self) {
            _ = try await recognizer().latex(forEquationImage: Data([1]), pdfText: nil)
        }
    }

    @Test func idIsStable() {
        #expect(recognizer().id == "gemini")
    }
}
}

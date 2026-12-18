import Foundation

public enum GeminiEndpoint {
    public static let base = URL(string: "https://generativelanguage.googleapis.com/v1beta")!
    public static let apiKeyURL = URL(string: "https://aistudio.google.com/apikey")!
}

/// Builds `URLRequest`s. The key goes in the `x-goog-api-key` header, never in the URL.
public struct GeminiRequestBuilder: Sendable {
    public var baseURL: URL
    /// nil leaves the model's default. Gemini 3 models are tuned for 1.0 and can loop at low temperatures.
    public var temperature: Double?
    /// Thinking models count their thoughts against this limit, so it is set well above answer length.
    public var maxOutputTokens: Int

    public init(baseURL: URL = GeminiEndpoint.base, temperature: Double? = nil, maxOutputTokens: Int = 32_768) {
        self.baseURL = baseURL
        self.temperature = temperature
        self.maxOutputTokens = maxOutputTokens
    }

    public func listModelsRequest(apiKey: String, pageToken: String? = nil) -> URLRequest {
        var comps = URLComponents(url: baseURL.appendingPathComponent("models"), resolvingAgainstBaseURL: false)!
        var items = [URLQueryItem(name: "pageSize", value: "1000")]
        if let pageToken { items.append(URLQueryItem(name: "pageToken", value: pageToken)) }
        comps.queryItems = items
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "GET"
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.timeoutInterval = 20
        return req
    }

    public func streamRequest(
        apiKey: String,
        modelID: String,
        instructions: String,
        contents: [GeminiContent],
        webSearch: Bool
    ) throws -> URLRequest {
        var comps = URLComponents(
            url: baseURL.appendingPathComponent("models/\(modelID):streamGenerateContent"),
            resolvingAgainstBaseURL: false
        )!
        comps.queryItems = [URLQueryItem(name: "alt", value: "sse")]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 300
        req.httpBody = try body(instructions: instructions, contents: contents, webSearch: webSearch)
        return req
    }

    public func body(instructions: String, contents: [GeminiContent], webSearch: Bool) throws -> Data {
        var root: [String: Any] = [
            "systemInstruction": ["parts": [["text": instructions]]],
            "contents": contents.map { ["role": $0.role.rawValue, "parts": [["text": $0.text]]] },
        ]
        var generationConfig: [String: Any] = ["maxOutputTokens": maxOutputTokens]
        if let temperature { generationConfig["temperature"] = temperature }
        root["generationConfig"] = generationConfig
        if webSearch {
            root["tools"] = [["google_search": [String: Any]()]]
        }
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    /// Non-streaming `generateContent` request that asks for JSON (`responseMimeType`, optional `responseSchema`).
    public func jsonRequest(
        apiKey: String,
        modelID: String,
        instructions: String,
        prompt: String,
        schema: [String: Any]?
    ) throws -> URLRequest {
        var req = URLRequest(url: baseURL.appendingPathComponent("models/\(modelID):generateContent"))
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 180
        var config: [String: Any] = ["maxOutputTokens": maxOutputTokens, "responseMimeType": "application/json"]
        if let schema { config["responseSchema"] = schema }
        if let temperature { config["temperature"] = temperature }
        let root: [String: Any] = [
            "systemInstruction": ["parts": [["text": instructions]]],
            "contents": [["role": "user", "parts": [["text": prompt]]]],
            "generationConfig": config,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return req
    }

    /// Non-streaming `generateContent` request with one prompt and one inline image. The image goes in
    /// `inline_data` (base64); nothing is uploaded to a file store.
    public func imageRequest(
        apiKey: String,
        modelID: String,
        instructions: String,
        prompt: String,
        imageData: Data,
        mimeType: String = "image/png"
    ) throws -> URLRequest {
        var req = URLRequest(url: baseURL.appendingPathComponent("models/\(modelID):generateContent"))
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 90
        var config: [String: Any] = ["maxOutputTokens": maxOutputTokens]
        if let temperature { config["temperature"] = temperature }
        let root: [String: Any] = [
            "systemInstruction": ["parts": [["text": instructions]]],
            "contents": [["role": "user", "parts": [
                ["text": prompt],
                ["inline_data": ["mime_type": mimeType, "data": imageData.base64EncodedString()]],
            ]]],
            "generationConfig": config,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return req
    }

    /// Joined answer text of a non-streaming response. Thought parts are skipped. Nil when there is none.
    public static func answerText(fromGenerateContent data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cand = (root["candidates"] as? [[String: Any]])?.first,
              let parts = (cand["content"] as? [String: Any])?["parts"] as? [[String: Any]] else { return nil }
        let text = parts.filter { ($0["thought"] as? Bool) != true }.compactMap { $0["text"] as? String }.joined()
        return text.isEmpty ? nil : text
    }
}

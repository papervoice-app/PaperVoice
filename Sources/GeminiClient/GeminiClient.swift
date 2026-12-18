import Foundation

/// Talks to the Gemini REST API. Inject a `URLSession` (with a mock `URLProtocol`) for tests.
public struct GeminiClient: Sendable {
    public let apiKey: String
    public let builder: GeminiRequestBuilder
    private let session: URLSession

    public init(apiKey: String, session: URLSession = .shared, builder: GeminiRequestBuilder = .init()) {
        self.apiKey = apiKey
        self.session = session
        self.builder = builder
    }

    /// Lists chat-capable Gemini models, newest first. Doubles as the "Test key" call.
    public func listModels() async throws -> [GeminiModelInfo] {
        guard !apiKey.isEmpty else { throw GeminiError.missingKey }
        var all: [GeminiModelInfo] = []
        var token: String?
        for _ in 0..<5 {
            let req = builder.listModelsRequest(apiKey: apiKey, pageToken: token)
            let (data, response) = try await dataRetrying(req)
            try Self.check(response: response, body: data)
            let page: (models: [GeminiModelInfo], nextPageToken: String?)
            do { page = try GeminiModelCatalog.parse(data) } catch { throw GeminiError.malformed("model list") }
            all += page.models
            guard let next = page.nextPageToken else { break }
            token = next
        }
        return GeminiModelCatalog.sorted(all)
    }

    /// Streams the answer; yields the accumulated state after every event.
    public func streamAnswer(
        modelID: String,
        instructions: String,
        contents: [GeminiContent],
        webSearch: Bool
    ) -> AsyncThrowingStream<GeminiAnswerAccumulator, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard !apiKey.isEmpty else { throw GeminiError.missingKey }
                    let req = try builder.streamRequest(
                        apiKey: apiKey, modelID: modelID, instructions: instructions,
                        contents: contents, webSearch: webSearch
                    )
                    var attempt = 0
                    var (bytes, response) = try await perform { try await session.bytes(for: req) }
                    while let http = response as? HTTPURLResponse, Self.isRetryable(http.statusCode), attempt < Self.maxRetries {
                        attempt += 1
                        try await Task.sleep(for: Self.backoff(attempt))
                        (bytes, response) = try await perform { try await session.bytes(for: req) }
                    }
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var body = Data()
                        for try await b in bytes { body.append(b); if body.count > 8_192 { break } }
                        throw GeminiError.from(status: http.statusCode, body: body)
                    }
                    var parser = GeminiSSEParser()
                    var acc = GeminiAnswerAccumulator()
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        if let update = try parser.feed(line: line) {
                            acc.apply(update)
                            continuation.yield(acc)
                        }
                    }
                    if let update = try parser.finish() {
                        acc.apply(update)
                        continuation.yield(acc)
                    }
                    try acc.validate()
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let e as URLError where e.code == .cancelled {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One non-streaming call that returns the model's JSON text. Used for small structured tasks such as topic sorting.
    public func generateJSON(modelID: String, instructions: String, prompt: String, schema: [String: Any]? = nil) async throws -> String {
        guard !apiKey.isEmpty else { throw GeminiError.missingKey }
        let req = try builder.jsonRequest(apiKey: apiKey, modelID: modelID, instructions: instructions, prompt: prompt, schema: schema)
        let (data, response) = try await dataRetrying(req)
        try Self.check(response: response, body: data)
        guard let text = GeminiRequestBuilder.answerText(fromGenerateContent: data) else { throw GeminiError.emptyResponse }
        return text
    }

    /// One non-streaming call that sends an image with a prompt and returns the model's plain text answer.
    public func generateText(modelID: String, instructions: String, prompt: String, imageData: Data, mimeType: String = "image/png") async throws -> String {
        guard !apiKey.isEmpty else { throw GeminiError.missingKey }
        let req = try builder.imageRequest(apiKey: apiKey, modelID: modelID, instructions: instructions, prompt: prompt,
                                           imageData: imageData, mimeType: mimeType)
        let (data, response) = try await dataRetrying(req)
        try Self.check(response: response, body: data)
        guard let text = GeminiRequestBuilder.answerText(fromGenerateContent: data) else { throw GeminiError.emptyResponse }
        return text
    }

    /// Gemini often answers 503 ("model overloaded") or 429 for a few seconds at a time.
    /// Those, and 500/502/504, are retried up to three times with growing, jittered waits.
    static let maxRetries = 3

    static func isRetryable(_ status: Int) -> Bool {
        [429, 500, 502, 503, 504].contains(status)
    }

    static func backoff(_ attempt: Int) -> Duration {
        let base = 1.0 * pow(2.0, Double(attempt - 1))
        return .milliseconds(Int((base + Double.random(in: 0...0.5)) * 1000))
    }

    private func dataRetrying(_ req: URLRequest) async throws -> (Data, URLResponse) {
        var attempt = 0
        while true {
            let (data, response) = try await perform { try await session.data(for: req) }
            if let http = response as? HTTPURLResponse, Self.isRetryable(http.statusCode), attempt < Self.maxRetries {
                attempt += 1
                try await Task.sleep(for: Self.backoff(attempt))
                continue
            }
            return (data, response)
        }
    }

    private func perform<T>(_ op: () async throws -> T) async throws -> T {
        do {
            return try await op()
        } catch let e as URLError {
            if let mapped = GeminiError.from(urlError: e) { throw mapped }
            throw e
        }
    }

    private static func check(response: URLResponse, body: Data) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw GeminiError.from(status: http.statusCode, body: body)
        }
    }
}

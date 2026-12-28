import Foundation

/// The internal streaming client for Lint's llama-server child.
struct LlamaServerProvider: LLMProvider {
    let id = ProviderKind.localLlama
    let port: Int
    let apiKey: String
    let session: URLSession
    let authorize: (@Sendable () async throws -> Void)?

    init(port: Int, apiKey: String, session: URLSession = LocalServerHTTP.session,
         authorize: (@Sendable () async throws -> Void)? = nil) {
        self.port = port
        self.apiKey = apiKey
        self.session = session
        self.authorize = authorize
    }

    func makeURLRequest(_ request: ChatRequest) throws -> URLRequest {
        guard (1...65535).contains(port),
              let url = URL(string: "http://\(LlamaServerLaunchPlan.host):\(port)/v1/chat/completions")
        else { throw LLMError.invalidURL }
        var urlRequest = URLRequest(url: url)
        // A model waking from idle can be silent while its weights load.
        urlRequest.timeoutInterval = 300
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty { urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        // llama-server closes SSE sockets despite advertising keep-alive (upstream #29680).
        urlRequest.setValue("close", forHTTPHeaderField: "Connection")
        var body: [String: Any] = [
            "model": request.model,
            "stream": true,
            "stream_options": ["include_usage": true],
            "max_tokens": request.maxTokens,
            "messages": [
                ["role": "system", "content": request.systemPrompt],
                ["role": "user", "content": request.userText]
            ]
        ]
        if let effort = request.reasoningEffort { body["reasoning_effort"] = effort.rawValue }
        if let temperature = request.temperature { body["temperature"] = temperature }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await authorize?()
                    try Task.checkCancellation()
                    let requestURL = try makeURLRequest(request)
                    let decoder = JSONDecoder()
                    var finishReason: String?
                    for try await payload in HTTPStream.ssePayloads(session: session, request: requestURL) {
                        guard let delta = LlamaStreamDelta.decode(payload, using: decoder) else { continue }
                        if let reason = delta.finishReason { finishReason = reason }
                        if let text = delta.text { continuation.yield(.text(text)) }
                        if let usage = delta.usage {
                            continuation.yield(.usage(usage))
                            // "length" covers both the context limit and the requested max_tokens.
                            if finishReason == "length", usage.completionTokens < request.maxTokens {
                                throw LLMError.contextExhausted
                            }
                        }
                    }
                    try Task.checkCancellation()
                    guard finishReason != nil else { throw LLMError.replyInterrupted }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

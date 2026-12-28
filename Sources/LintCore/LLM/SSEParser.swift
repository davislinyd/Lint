import Foundation

public enum SSEParser: Sendable {
    public static func payload(fromLine line: String) -> String? {
        var trimmed = line
        if trimmed.hasSuffix("\r") {
            trimmed.removeLast()
        }
        guard trimmed.hasPrefix("data:") else { return nil }
        let value = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
}

struct LlamaStreamDelta: Sendable {
    let text: String?
    let finishReason: String?
    let usage: TokenUsage?

    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                var content: String?
            }
            var delta: Delta?
            var finishReason: String?

            enum CodingKeys: String, CodingKey {
                case delta
                case finishReason = "finish_reason"
            }
        }
        struct Usage: Decodable {
            var promptTokens: Int?
            var completionTokens: Int?
            var totalTokens: Int?
            var promptTokensDetails: PromptDetails?
            var completionTokensDetails: CompletionDetails?

            enum CodingKeys: String, CodingKey {
                case promptTokens = "prompt_tokens"
                case completionTokens = "completion_tokens"
                case totalTokens = "total_tokens"
                case promptTokensDetails = "prompt_tokens_details"
                case completionTokensDetails = "completion_tokens_details"
            }

            struct PromptDetails: Decodable {
                var cachedTokens: Int?
                enum CodingKeys: String, CodingKey { case cachedTokens = "cached_tokens" }
            }
            struct CompletionDetails: Decodable {
                var reasoningTokens: Int?
                enum CodingKeys: String, CodingKey { case reasoningTokens = "reasoning_tokens" }
            }
        }

        var choices: [Choice]?
        var usage: Usage?
    }

    static func decode(_ payload: String, using decoder: JSONDecoder) -> LlamaStreamDelta? {
        guard let chunk = try? decoder.decode(Chunk.self, from: Data(payload.utf8)) else { return nil }
        let choice = chunk.choices?.first
        let text = choice?.delta?.content
        let usage = chunk.usage.map { value in
            let prompt = value.promptTokens ?? 0
            let completion = value.completionTokens ?? 0
            return TokenUsage(
                promptTokens: prompt,
                completionTokens: completion,
                reasoningTokens: value.completionTokensDetails?.reasoningTokens ?? 0,
                cachedPromptTokens: value.promptTokensDetails?.cachedTokens ?? 0,
                totalTokens: value.totalTokens ?? (prompt + completion)
            )
        }
        return LlamaStreamDelta(text: text == "" ? nil : text, finishReason: choice?.finishReason, usage: usage)
    }
}

import Foundation

public enum ProviderKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case automatic
    case appleIntelligence
    case localLlama

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .automatic: String(localized: "自動")
        case .appleIntelligence: "Apple Intelligence"
        case .localLlama: String(localized: "本機 llama.cpp（由 Lint 管理）")
        }
    }

    public var defaultModel: String {
        switch self {
        case .automatic, .appleIntelligence: "SystemLanguageModel"
        case .localLlama: ModelCatalog.recommended.huggingFaceSpec
        }
    }

    public var mayUseManagedLocalServer: Bool { self == .localLlama || self == .automatic }
}

public enum ReasoningEffort: String, Codable, CaseIterable, Sendable, Identifiable {
    case low
    case medium
    case high

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .low: String(localized: "Low（較快）")
        case .medium: "Medium"
        case .high: String(localized: "High（較慢）")
        }
    }
}

public struct ChatRequest: Sendable {
    public var model: String
    public var systemPrompt: String
    public var userText: String
    public var maxTokens: Int
    /// llama-server `reasoning_effort`. Nil omits the field.
    public var reasoningEffort: ReasoningEffort?
    /// Sampling temperature for llama-server. Nil omits the field, so the server's own default applies.
    public var temperature: Double?
    /// The request rewrites the user's own text (proofread, translate, tone). A provider with a
    /// safety mode made for transforming content may use it; nothing else reads this.
    public var transformsUserText: Bool

    public init(
        model: String,
        systemPrompt: String,
        userText: String,
        maxTokens: Int = 4096,
        reasoningEffort: ReasoningEffort? = .low,
        temperature: Double? = nil,
        transformsUserText: Bool = false
    ) {
        self.model = model
        self.systemPrompt = systemPrompt
        self.userText = userText
        self.maxTokens = maxTokens
        self.reasoningEffort = reasoningEffort
        self.temperature = temperature
        self.transformsUserText = transformsUserText
    }
}

public enum LLMError: Error, LocalizedError, Sendable {
    case invalidURL
    case httpStatus(Int, String)
    /// Lint's local model stopped writing because its context was full, not because it was done.
    case contextExhausted
    /// The connection to Lint's local model ended before the answer did (the server quit, say).
    case replyInterrupted
    case responseFailed
    case responseInterrupted
    case decoding
    case unresolvedProvider

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            String(localized: "本機模型服務的埠號無效。")
        case .httpStatus(let code, let body):
            // llama-server's own words for "the prompt does not fit" are raw JSON; the text is
            // never cut short, so say what happened and what to do about it.
            body.contains("exceed_context_size_error")
                ? Self.textTooLongForLocalAI
                : String(localized: "HTTP \(code)：\(body)")
        case .contextExhausted:
            Self.textTooLongForLocalAI
        case .replyInterrupted:
            String(localized: "本機 AI 在回覆完成前中斷了，請再試一次。")
        case .responseFailed:
            String(localized: "模型服務無法完成回覆，請稍後重試。")
        case .responseInterrupted:
            String(localized: "模型連線在回覆完成前中斷，請重試。")
        case .decoding:
            String(localized: "無法解析模型回應")
        case .unresolvedProvider:
            String(localized: "尚未決定要用哪個 AI 引擎")
        }
    }

    private static var textTooLongForLocalAI: String {
        String(localized: "這段文字對本機 AI 來說太長了。請分段處理，或在「設定 → 模型 → 進階」的額外參數加上較大的 -c（例如 -c 16384）後重新啟動。")
    }
}

public struct TokenUsage: Sendable, Equatable {
    public var promptTokens: Int
    public var completionTokens: Int
    public var reasoningTokens: Int
    public var cachedPromptTokens: Int
    public var totalTokens: Int

    public init(
        promptTokens: Int,
        completionTokens: Int,
        reasoningTokens: Int = 0,
        cachedPromptTokens: Int = 0,
        totalTokens: Int
    ) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.reasoningTokens = reasoningTokens
        self.cachedPromptTokens = cachedPromptTokens
        self.totalTokens = totalTokens
    }

    public var summary: String {
        var parts = ["prompt \(promptTokens)"]
        if reasoningTokens > 0 {
            parts.append("reasoning \(reasoningTokens)")
        }
        parts.append("completion \(completionTokens)")
        if cachedPromptTokens > 0 {
            parts.append("cached \(cachedPromptTokens)")
        }
        parts.append("total \(totalTokens)")
        return parts.joined(separator: " · ")
    }
}

public enum StreamEvent: Sendable, Equatable {
    case text(String)
    case usage(TokenUsage)
}


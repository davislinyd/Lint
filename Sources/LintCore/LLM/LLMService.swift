import Foundation

public struct LLMRuntimeConfig: Sendable {
    public let kind: ProviderKind
    public let model: String
    public let localPort: Int?

    public init(kind: ProviderKind, model: String, localPort: Int? = nil) {
        self.kind = kind
        self.model = model
        self.localPort = localPort
    }
}

public struct LocalModelAccess: Sendable {
    let key: LocalServerKey
    let authorize: @Sendable (Int) async throws -> Void

    public init(key: LocalServerKey, authorize: @escaping @Sendable (Int) async throws -> Void) {
        self.key = key
        self.authorize = authorize
    }
}

public struct LLMService: Sendable {
    private let localModel: LocalModelAccess?

    public init(localModel: LocalModelAccess? = nil) {
        self.localModel = localModel
    }

    public func provider(for config: LLMRuntimeConfig) throws -> any LLMProvider {
        switch config.kind {
        case .automatic:
            throw LLMError.unresolvedProvider
        case .appleIntelligence:
            return AppleFoundationModelProvider()
        case .localLlama:
            guard let port = config.localPort, (1...65535).contains(port) else { throw LLMError.invalidURL }
            guard let localModel else { throw LocalAIError.serverNotRunning(port: port) }
            return LlamaServerProvider(port: port, apiKey: localModel.key.value, session: LocalServerHTTP.session) {
                try await localModel.authorize(port)
            }
        }
    }

    public func stream(config: LLMRuntimeConfig, request: ChatRequest) throws -> AsyncThrowingStream<StreamEvent, Error> {
        try provider(for: config).stream(request)
    }
}

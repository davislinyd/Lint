import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXVLM
import Tokenizers

private struct LocalTokenizer: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { upstream.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens) }
    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?) throws -> [Int] {
        try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
    }
}

private struct LocalTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        LocalTokenizer(upstream: try await AutoTokenizer.from(modelFolder: directory))
    }
}

private struct Command: Decodable, Sendable {
    var command: String
    var id: String?
    var systemPrompt: String?
    var userText: String?
    var maxTokens: Int?
    var temperature: Float?
}

private func emit(_ value: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return }
    data.append(10)
    try? FileHandle.standardOutput.write(contentsOf: data)
}

private actor Engine {
    let directory: URL
    let kind: String
    var model: ModelContainer?
    var active: Task<Void, Never>?
    var activeID: String?

    init(directory: URL, kind: String) {
        self.directory = directory
        self.kind = kind
    }

    func load() async throws {
        let start = ContinuousClock.now
        Memory.cacheLimit = 128 * 1_048_576
        Memory.memoryLimit = 8 * 1_073_741_824
        if kind == "vlm" {
            model = try await VLMModelFactory.shared.loadContainer(from: directory, using: LocalTokenizerLoader())
        } else {
            model = try await LLMModelFactory.shared.loadContainer(from: directory, using: LocalTokenizerLoader())
        }
        let elapsed = start.duration(to: .now)
        emit([
            "event": "ready", "loadSeconds": Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
            "activeBytes": Memory.activeMemory, "cacheBytes": Memory.cacheMemory, "peakBytes": Memory.peakMemory,
        ])
    }

    func handle(_ command: Command) async {
        let token = command.id ?? "control"
        switch command.command {
        case "generate":
            guard active == nil else {
                emit(["event": "error", "id": token, "message": "generation already active"])
                return
            }
            activeID = token
            active = Task { await self.generate(command, id: token) }
        case "cancel":
            if command.id == activeID { active?.cancel() }
        case "unload":
            active?.cancel()
            await active?.value
            model = nil
            Memory.clearCache()
            emit(["event": "unloaded", "id": token, "activeBytes": Memory.activeMemory, "cacheBytes": Memory.cacheMemory])
        case "load":
            guard active == nil, model == nil else {
                emit(["event": "error", "id": token, "message": "model is already loaded or busy"])
                return
            }
            do { try await load() } catch { emit(["event": "error", "id": token, "message": error.localizedDescription]) }
        case "stats":
            emit(["event": "stats", "id": token, "activeBytes": Memory.activeMemory, "cacheBytes": Memory.cacheMemory, "peakBytes": Memory.peakMemory])
        default: emit(["event": "error", "id": token, "message": "unknown command"])
        }
    }

    private func generate(_ command: Command, id: String) async {
        defer { active = nil; activeID = nil }
        guard let model, let instructions = command.systemPrompt, let text = command.userText,
              let maxTokens = command.maxTokens, (1...8192).contains(maxTokens) else {
            emit(["event": "error", "id": id, "message": "model unloaded or invalid request"])
            return
        }
        var session: ChatSession?
        do {
            // Same template and thinking switch for the context check and actual generation.
            let tokens = try await model.perform { context in
                try context.tokenizer.applyChatTemplate(
                    messages: [["role": "system", "content": instructions], ["role": "user", "content": text]],
                    tools: nil, additionalContext: ["enable_thinking": false]
                ).count
            }
            guard tokens + maxTokens <= 8192 else {
                emit(["event": "error", "id": id, "message": "context exceeds 8192 tokens"])
                return
            }
            let currentSession = ChatSession(
                model, instructions: instructions,
                generateParameters: GenerateParameters(
                    maxTokens: maxTokens, maxKVSize: 8192, kvBits: 8,
                    temperature: command.temperature ?? 0.3, topP: 0.95, topK: 40, minP: 0.05
                ),
                additionalContext: ["enable_thinking": false]
            )
            session = currentSession
            for try await event in currentSession.streamDetails(to: text) {
                try Task.checkCancellation()
                switch event {
                case .chunk(let text): emit(["event": "text", "id": id, "text": text])
                case .info(let info):
                    emit(["event": "usage", "id": id, "promptTokens": info.promptTokenCount, "completionTokens": info.generationTokenCount])
                default: break
                }
            }
            await currentSession.clear()
            Memory.clearCache()
            emit(["event": "done", "id": id, "cancelled": Task.isCancelled, "activeBytes": Memory.activeMemory, "cacheBytes": Memory.cacheMemory])
        } catch is CancellationError {
            await session?.clear()
            Memory.clearCache()
            emit(["event": "done", "id": id, "cancelled": true])
        } catch {
            await session?.clear()
            Memory.clearCache()
            emit(["event": "error", "id": id, "message": error.localizedDescription])
        }
    }
}

// Local files and stdio only: no listener, runtime downloader, or remote code execution.
@main
struct MLXRuntime {
    static func main() async throws {
        guard CommandLine.arguments.count == 3, ["llm", "vlm"].contains(CommandLine.arguments[2]) else {
            throw NSError(domain: "MLXRuntime", code: 1, userInfo: [NSLocalizedDescriptionKey: "usage: MLXRuntime <verified-model-directory> llm|vlm"])
        }
        let engine = Engine(directory: URL(fileURLWithPath: CommandLine.arguments[1]), kind: CommandLine.arguments[2])
        try await engine.load()
        let commands = AsyncStream<Data> { continuation in
            DispatchQueue(label: "lint.benchmark.input").async {
                while let line = readLine() { continuation.yield(Data(line.utf8)) }
                continuation.finish()
            }
        }
        for await data in commands {
            do { await engine.handle(try JSONDecoder().decode(Command.self, from: data)) }
            catch { emit(["event": "error", "id": "control", "message": "invalid JSON command"]) }
        }
        await engine.handle(Command(command: "unload"))
    }
}

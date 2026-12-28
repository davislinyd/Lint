import Foundation

@testable import LintCore

/// Research-only JSON-lines adapter; no MLX dependency is linked into Lint or its tests.
final class ProcessModelProvider: LLMProvider, @unchecked Sendable {
    let id: ProviderKind = .localLlama
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var ready = false
    private var exited = false
    private var active: (String, AsyncThrowingStream<StreamEvent, Error>.Continuation)?

    init(executable: String, modelDirectory: String, kind: String) throws {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [modelDirectory, kind]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        process.terminationHandler = { [weak self] _ in self?.ended() }
        try process.run()
        let handle = output.fileHandleForReading
        DispatchQueue(label: "lint.eval.model-output").async { [weak self] in
            var buffer = Data()
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                buffer.append(data)
                while let end = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<end])
                    buffer.removeSubrange(...end)
                    self?.receive(line)
                }
            }
            self?.ended()
        }
    }

    func waitUntilReady() async throws {
        let deadline = ContinuousClock.now + .seconds(600)
        while !lock.withLock({ ready }) {
            if lock.withLock({ exited }) { throw LLMError.responseFailed }
            if ContinuousClock.now >= deadline { throw LLMError.responseInterrupted }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func close() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let token = UUID().uuidString
            let accepted = lock.withLock {
                guard active == nil, !exited else { return false }
                active = (token, continuation)
                return true
            }
            guard accepted else {
                continuation.finish(throwing: LLMError.responseFailed)
                return
            }
            continuation.onTermination = { [weak self] _ in
                guard let self, self.lock.withLock({ self.active?.0 == token }) else { return }
                self.send(["command": "cancel", "id": token])
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 300) { [weak self] in
                guard let self, self.lock.withLock({ self.active?.0 == token }) else { return }
                continuation.finish(throwing: LLMError.responseInterrupted)
            }
            send([
                "command": "generate", "id": token, "systemPrompt": request.systemPrompt,
                "userText": request.userText, "maxTokens": request.maxTokens,
                "temperature": request.temperature ?? 0.3,
            ])
        }
    }

    private func send(_ value: [String: Any]) {
        do {
            var data = try JSONSerialization.data(withJSONObject: value)
            data.append(10)
            try writeLock.withLock { try input.fileHandleForWriting.write(contentsOf: data) }
        } catch { ended() }
    }

    private func receive(_ data: Data) {
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = value["event"] as? String else { return }
        if event == "ready" {
            lock.withLock { ready = true }
            return
        }
        let continuation = lock.withLock { () -> AsyncThrowingStream<StreamEvent, Error>.Continuation? in
            guard active?.0 == value["id"] as? String else { return nil }
            let result = active?.1
            if event == "done" || event == "error" { active = nil }
            return result
        }
        guard let continuation else { return }
        switch event {
        case "text":
            if let text = value["text"] as? String { continuation.yield(.text(text)) }
        case "usage":
            continuation.yield(.usage(TokenUsage(
                promptTokens: value["promptTokens"] as? Int ?? 0,
                completionTokens: value["completionTokens"] as? Int ?? 0,
                totalTokens: (value["promptTokens"] as? Int ?? 0) + (value["completionTokens"] as? Int ?? 0)
            )))
        case "done": continuation.finish()
        case "error": continuation.finish(throwing: LLMError.responseFailed)
        default: break
        }
    }

    private func ended() {
        let continuation = lock.withLock {
            exited = true
            defer { active = nil }
            return active?.1
        }
        continuation?.finish(throwing: LLMError.replyInterrupted)
    }
}

import Foundation
import XCTest

@testable import LintCore

final class ProcessModelProviderTests: XCTestCase {
    private func fixture(_ response: String) throws -> (ProcessModelProvider, URL) {
        let directory = TestSupport.repoRoot.appendingPathComponent(".build/process-model-tests/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("model.sh")
        try """
        #!/bin/sh
        printf '%s\\n' '{"event":"ready"}'
        while IFS= read -r request; do
          token=$(printf '%s' "$request" | sed -n 's/.*"id":"\\([^"]*\\)".*/\\1/p')
          \(response)
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return (try ProcessModelProvider(executable: script.path, modelDirectory: directory.path, kind: "llm"), directory)
    }

    func testStreamsTextAndUsageUntilDone() async throws {
        let (provider, directory) = try fixture("""
        printf '{"event":"text","id":"%s","text":"Hello"}\\n' "$token"
        printf '{"event":"usage","id":"%s","promptTokens":4,"completionTokens":1}\\n' "$token"
        printf '{"event":"done","id":"%s"}\\n' "$token"
        """)
        defer { provider.close(); try? FileManager.default.removeItem(at: directory) }
        try await provider.waitUntilReady()
        var events: [StreamEvent] = []
        for try await event in provider.stream(ChatRequest(model: "fixture", systemPrompt: "", userText: "Hi")) { events.append(event) }
        XCTAssertEqual(events, [.text("Hello"), .usage(TokenUsage(promptTokens: 4, completionTokens: 1, totalTokens: 5))])
        // A completed request releases the single-generation gate.
        for try await _ in provider.stream(ChatRequest(model: "fixture", systemPrompt: "", userText: "Again")) {}
    }

    func testUnexpectedEOFDoesNotAcceptPartialText() async throws {
        let (provider, directory) = try fixture("""
        printf '{"event":"text","id":"%s","text":"Partial"}\\n' "$token"
        exit 0
        """)
        defer { provider.close(); try? FileManager.default.removeItem(at: directory) }
        try await provider.waitUntilReady()
        do {
            for try await _ in provider.stream(ChatRequest(model: "fixture", systemPrompt: "", userText: "Hi")) {}
            XCTFail("an EOF before done must fail")
        } catch { XCTAssertTrue(error is LLMError) }
    }
}

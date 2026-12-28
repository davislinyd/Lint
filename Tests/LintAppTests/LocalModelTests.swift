import Foundation
import Network
import os
import XCTest
@testable import Lint
import LintCore

@MainActor
final class LocalModelTests: XCTestCase {
    func testAListenerThatAnswersHTTPIsNeitherContactedNorStopped() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        let connections = OSAllocatedUnfairLock(initialState: 0)
        let queue = DispatchQueue(label: "lint.test.foreign-listener")
        listener.newConnectionHandler = { connection in
            connections.withLock { $0 += 1 }
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let response = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".utf8)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        for _ in 0..<50 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let port = Int(try XCTUnwrap(listener.port).rawValue)
        guard port > 0 else { return XCTFail("Loopback listener did not bind") }
        let manager = LocalLlamaServerManager.shared
        let plan = LlamaServerLaunchPlan(executableURL: URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
        do {
            try await manager.start(plan: plan, port: port, generation: manager.startGeneration)
            XCTFail("a foreign listener must be refused")
        } catch let error as LocalAIError {
            XCTAssertEqual(error, .portInUse(port: port))
        }
        XCTAssertNil(manager.runningPID)
        _ = manager.stop(port: port)
        XCTAssertEqual(connections.withLock { $0 }, 0)

        // The fixture is still reachable after Start and Stop. This is the only HTTP request it gets.
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/models"))
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        let (_, response) = try await LocalServerHTTP.session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(connections.withLock { $0 }, 1)
    }

    func testOwnedChildRequiresStdinKeyStreamsAndRestarts() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let reservation = try NWListener(using: parameters)
        reservation.newConnectionHandler = { $0.cancel() }
        reservation.start(queue: DispatchQueue(label: "lint.test.reserve"))
        defer { reservation.cancel() }
        for _ in 0..<100 where (reservation.port?.rawValue ?? 0) == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let port = Int(try XCTUnwrap(reservation.port).rawValue)
        guard port > 0 else { return XCTFail("Loopback listener did not bind") }
        reservation.cancel()

        // A real child with the same stdin and HTTP contract, without a runtime or model download.
        let script = #"""
        import http.server, signal, sys
        signal.alarm(20)
        key = sys.stdin.readline().strip()
        assert key
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.headers.get("Authorization") != "Bearer " + key:
                    self.send_error(401)
                    return
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"{}")
            def do_POST(self):
                if self.headers.get("Authorization") != "Bearer " + key:
                    self.send_error(401)
                    return
                self.rfile.read(int(self.headers["Content-Length"]))
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                self.wfile.write(b'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n')
        http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
        """#
        let plan = LlamaServerLaunchPlan(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-I", "-c", script, String(port)]
        )
        let manager = LocalLlamaServerManager.shared
        defer { manager.stopIfStartedByUs() }
        let service = LLMService(localModel: LocalModelAccess(key: manager.serverKey) { port in
            try await manager.authorizeRequest(port: port)
        })
        for _ in 0..<2 {
            try await manager.start(plan: plan, port: port, generation: manager.startGeneration)
            XCTAssertTrue(manager.isReadyForInference(port: port))
            XCTAssertFalse(manager.isReadyForInference(port: port + 1))
            let config = LLMRuntimeConfig(kind: .localLlama, model: "demo", localPort: port)
            let request = ChatRequest(model: "demo", systemPrompt: "Test", userText: "Hello")
            var events: [StreamEvent] = []
            for try await event in try service.stream(config: config, request: request) { events.append(event) }
            XCTAssertEqual(events, [.text("ok")])
            manager.stopIfStartedByUs()
            XCTAssertFalse(manager.isReadyForInference(port: port))
            let stopped = try await manager.waitForManagedStop(timeout: .seconds(5))
            XCTAssertTrue(stopped)
            XCTAssertNil(manager.runningPID)
        }
    }

    func testUpgradePersistsAutomaticAndKeepsLocalModelSettings() async throws {
        let name = "lint-model-upgrade-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("openaiCompatible", forKey: "app.lint.providerKind")
        defaults.set("http://127.0.0.1:8000/v1", forKey: "app.lint.url.openaiCompatible")
        defaults.set("example/custom:q4", forKey: "app.lint.model.localLlama")
        defaults.set(true, forKey: "app.lint.localServer.migratedManagedModel")
        defaults.set("custom", forKey: "app.lint.localServer.modelSource")
        defaults.set(false, forKey: "app.lint.localServer.autoStart")

        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.providerKind, .automatic)
        XCTAssertTrue(settings.showRetiredSourceNotice)
        XCTAssertEqual(settings.localAIConfiguration.effectiveHuggingFaceSpec, "example/custom:q4")
        XCTAssertFalse(settings.localServerAutoStart)
        XCTAssertEqual(defaults.string(forKey: "app.lint.url.openaiCompatible"), "http://127.0.0.1:8000/v1")
        settings.showRetiredSourceNotice = false
        let reopened = SettingsStore(defaults: defaults)
        XCTAssertEqual(reopened.providerKind, .automatic)
        XCTAssertFalse(reopened.showRetiredSourceNotice)
    }
}

import Foundation
import LintCore

/// Owns the llama-server child and accepts replies only from its loopback port.
@MainActor
final class LocalLlamaServerManager: LocalServerControlling {
    static let shared = LocalLlamaServerManager()

    private(set) var status: LocalServerStatus = .stopped {
        didSet { if status != oldValue { onStatusChange?(status) } }
    }
    var onStatusChange: ((LocalServerStatus) -> Void)?
    var onInference: (() -> Void)?
    private(set) var logTail = ""
    let serverKey = LocalServerKey.generate()
    private let lifetime = ManagedServerLifetime()
    var startGeneration: UInt64 { lifetime.generation }
    private var process: Process? { lifetime.process }
    private var processPort: Int?
    private var authenticated = false
    private var logBuffer: BoundedLogBuffer?
    private var logPipe: Pipe?

    private init() {}

    var runningPID: Int32? {
        guard let process, process.isRunning else { return nil }
        return process.processIdentifier
    }

    func authorizeRequest(port: Int) async throws {
        try await verifyListener(port: port)
        onInference?()
    }

    private func verifyListener(port: Int) async throws {
        if lifetime.isStopping { throw LocalAIError.serverStopping }
        let generation = lifetime.generation
        guard isReadyForInference(port: port), let process else {
            throw LocalAIError.serverNotRunning(port: port)
        }
        let listeners = await Self.listeners(on: port)
        try lifetime.check(generation)
        guard owns(port: port, process: process, listeners: listeners) else {
            if !listeners.isEmpty { throw LocalAIError.portInUse(port: port) }
            throw LocalAIError.serverNotRunning(port: port)
        }
    }

    func isReadyForInference(port: Int) -> Bool {
        authenticated && processPort == port && runningPID != nil && !lifetime.isStopping
    }

    private func probeOwned(port: Int, key: LocalServerKey?) async -> LocalServerProbe {
        guard let url = URL(string: "http://\(LlamaServerLaunchPlan.host):\(port)/v1/models") else { return .unreachable }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.5
        if let key { request.setValue("Bearer \(key.value)", forHTTPHeaderField: "Authorization") }
        guard let (_, response) = try? await LocalServerHTTP.session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode
        else { return .unreachable }
        switch status {
        case 200: return .ready
        case 401: return .rejectedKey
        default: return .unexpected(status)
        }
    }

    func isSleeping(port: Int) async -> Bool? {
        guard (try? await verifyListener(port: port)) != nil,
              let url = URL(string: "http://\(LlamaServerLaunchPlan.host):\(port)/props")
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.5
        request.setValue("Bearer \(serverKey.value)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await LocalServerHTTP.session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let props = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return props["is_sleeping"] as? Bool
    }

    @discardableResult
    func start(plan: LlamaServerLaunchPlan, port: Int, generation: UInt64) async throws -> Bool {
        try lifetime.check(generation)
        let stopped = try await waitForManagedStop(timeout: .seconds(5))
        try lifetime.check(generation)
        guard stopped else { throw LocalAIError.serverStopping }
        // Check without making an HTTP request. Recheck ownership after the await, since another
        // start may have launched our child while this one was waiting for lsof.
        let listeners = await Self.listeners(on: port)
        try lifetime.check(generation)
        if let process, process.isRunning {
            guard processPort == port else { throw LocalAIError.portInUse(port: port) }
            if !authenticated { try await awaitHealthy(port: port, process: process, generation: generation) }
            return false
        }
        guard listeners.isEmpty else {
            let error = LocalAIError.portInUse(port: port)
            status = .failed(error.localizedDescription)
            throw error
        }

        let child = Process()
        child.executableURL = plan.executableURL
        child.arguments = plan.arguments
        child.environment = LlamaServerEnvironment.make(inherited: ProcessInfo.processInfo.environment)
        let input = Pipe()
        child.standardInput = input
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe
        let buffer = BoundedLogBuffer()
        status = .starting
        logTail = ""
        child.terminationHandler = { [weak self] child in
            Task { @MainActor in self?.didExit(child) }
        }
        do {
            try child.run()
        } catch {
            let failure = LocalAIError.launchFailed(String(localized: "無法啟動 llama-server：\(error.localizedDescription)"))
            status = .failed(failure.localizedDescription)
            throw failure
        }
        lifetime.adopt(child)
        processPort = port
        authenticated = false
        logBuffer = buffer
        logPipe = pipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            else { buffer.append(data) }
        }
        // The key goes in through stdin, never through process arguments or diagnostics.
        try? input.fileHandleForWriting.write(contentsOf: Data((serverKey.value + "\n").utf8))
        try? input.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
        DiagnosticLog.shared.log("server", "launch pid=\(child.processIdentifier) port=\(port)")
        try await awaitHealthy(port: port, process: child, generation: generation)
        return true
    }

    private func owns(port: Int, process: Process, listeners: Set<Int32>) -> Bool {
        self.process === process && process.isRunning && !lifetime.isStopping
            && processPort == port && listeners == [process.processIdentifier]
    }

    private func awaitHealthy(port: Int, process: Process, generation: UInt64) async throws {
        let deadline = ContinuousClock.now + .seconds(600)
        do {
            while ContinuousClock.now < deadline {
                try lifetime.check(generation)
                guard self.process === process, process.isRunning else { throw exitedError }
                if authenticated { return }
                let listeners = await Self.listeners(on: port)
                try lifetime.check(generation)
                if owns(port: port, process: process, listeners: listeners) {
                    let withoutKey = await probeOwned(port: port, key: nil)
                    try lifetime.check(generation)
                    // /v1/models returns 503 during loading. An unprotected 200 is never ready.
                    if withoutKey == .ready {
                        throw LocalAIError.launchFailed(String(localized: "本機模型服務未啟用金鑰驗證。"))
                    }
                    if withoutKey == .rejectedKey,
                       owns(port: port, process: process, listeners: listeners),
                       await probeOwned(port: port, key: serverKey) == .ready {
                        try lifetime.check(generation)
                        guard owns(port: port, process: process, listeners: listeners) else { throw exitedError }
                        authenticated = true
                        status = .running(pid: process.processIdentifier, managedByLint: true)
                        DiagnosticLog.shared.log("server", "ready pid=\(process.processIdentifier)")
                        return
                    }
                } else if !listeners.isEmpty {
                    throw LocalAIError.portInUse(port: port)
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            let failure = LocalAIError.startTimeout(seconds: 600)
            status = .failed(failure.localizedDescription)
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch LocalAIError.startTimeout(let seconds) {
            throw LocalAIError.startTimeout(seconds: seconds)
        } catch {
            try lifetime.check(generation)
            if self.process === process {
                logTail = logBuffer?.tail() ?? ""
                lifetime.requestStop()
                authenticated = false
                status = .failed(error.localizedDescription)
            }
            throw error
        }
    }

    private var exitedError: LocalAIError {
        .launchFailed(String(localized: "llama-server 已結束（可能是參數錯誤或模型下載失敗）。請在設定的「詳細資訊」查看最後的輸出。"))
    }

    private func didExit(_ child: Process) {
        guard process === child else { return }
        lifetime.reapExited()
        clearOwnedState()
        switch status {
        case .stopping: status = .stopped
        case .starting, .running: status = .failed(exitedError.localizedDescription)
        default: break
        }
    }

    private func clearOwnedState() {
        guard processPort != nil else { return }
        logTail = logBuffer?.tail() ?? ""
        logPipe?.fileHandleForReading.readabilityHandler = nil
        logPipe = nil
        logBuffer = nil
        processPort = nil
        authenticated = false
    }

    func stopIfStartedByUs() {
        authenticated = false
        lifetime.requestStop()
        if lifetime.isStopping {
            status = .stopping
        } else {
            clearOwnedState()
            status = .stopped
        }
    }

    func waitForManagedStop(timeout: Duration) async throws -> Bool {
        let stopped = try await lifetime.waitForStop(timeout: timeout)
        if stopped, process == nil {
            clearOwnedState()
            if status == .stopping { status = .stopped }
        }
        return stopped
    }

    func stop(port: Int) -> String {
        let hadProcess = runningPID != nil
        stopIfStartedByUs()
        return hadProcess
            ? String(localized: "正在停止 Lint 管理的 llama-server…")
            : String(localized: "Lint 管理的本機模型服務未在執行。")
    }

    func refreshStatus(port: Int) async {
        if let process, !process.isRunning { didExit(process) }
    }

    private nonisolated static func listeners(on port: Int) async -> Set<Int32> {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return Set<Int32>() }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return Set(String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { Int32($0) })
        }.value
    }
}

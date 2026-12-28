import Foundation

/// Holds only a process this Lint launched. Stopping never discovers or signals other processes.
@MainActor
public final class ManagedServerLifetime {
    public private(set) var process: Process?
    public private(set) var generation: UInt64 = 0
    private var stopping = false

    public init() {}

    public var isStopping: Bool { stopping && process?.isRunning == true }

    public func check(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard generation == self.generation else { throw CancellationError() }
    }

    public func adopt(_ process: Process) {
        precondition(self.process?.isRunning != true, "the previous owned process must exit first")
        self.process = process
        stopping = false
    }

    public func requestStop() {
        generation &+= 1 // Invalidates starts still suspended in a health check, even without a PID.
        guard let process, process.isRunning else {
            reapExited()
            return
        }
        if !stopping {
            stopping = true
            process.terminate()
        }
    }

    /// A timeout keeps ownership and the stopping state; it never escalates to SIGKILL.
    public func waitForStop(timeout: Duration = .seconds(5)) async throws -> Bool {
        guard stopping, let process else { return true }
        let deadline = ContinuousClock.now + timeout
        while process.isRunning {
            try Task.checkCancellation()
            if ContinuousClock.now >= deadline { return false }
            try await Task.sleep(for: .milliseconds(25))
        }
        if self.process === process { reapExited() }
        return true
    }

    public func reapExited() {
        guard process?.isRunning != true else { return }
        process = nil
        stopping = false
    }
}

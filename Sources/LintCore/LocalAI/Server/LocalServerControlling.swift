import Foundation

public enum LocalServerStatus: Equatable, Sendable {
    case stopped
    case starting
    case stopping
    case running(pid: Int32?, managedByLint: Bool)
    case failed(String)
}

extension LocalServerStatus {
    /// The status after looking at the port and at Lint's own process again. A failure keeps its reason
    /// until the next start (looking again must not wipe it, or the setup screen would say "not running"
    /// with no explanation), unless the process turns out to be alive, which means it is still loading.
    public func refreshed(healthy: Bool, managedProcessRunning: Bool, pid: Int32?, managedByLint: Bool) -> LocalServerStatus {
        if self == .stopping { return managedProcessRunning ? .stopping : .stopped }
        if healthy { return .running(pid: pid, managedByLint: managedByLint) }
        if managedProcessRunning { return .starting }
        switch self {
        case .starting, .failed: return self
        case .stopped, .running, .stopping: return .stopped
        }
    }
}

/// What `/v1/models` said when asked with Lint's key.
public enum LocalServerProbe: Equatable, Sendable {
    /// Nothing answered.
    case unreachable
    case ready
    /// A server answered but wants another key: not one Lint started in this process.
    case rejectedKey
    /// Anything else, such as 503 while a model loads (b11046 says so before it looks at the key).
    case unexpected(Int)
}

/// Whether a running server holds its model, from `is_sleeping` in `/props` (`--sleep-idle-seconds`).
public enum LocalModelSleepState: Equatable, Sendable {
    case awake
    case asleep
    /// Was asleep and `/props` stopped answering: measured against b11046, it answers within a few
    /// milliseconds while generating but not at all while a request loads the model back (29 s once).
    case waking
    /// Not asked yet, or a server that does not say (no `/props`, or no `is_sleeping` in it).
    case unknown

    /// The state after asking `/props` again; `isSleeping` is nil when it did not answer.
    public func updated(isSleeping: Bool?) -> LocalModelSleepState {
        switch isSleeping {
        case true?: return .asleep
        case false?: return .awake
        case nil: return self == .asleep || self == .waking ? .waking : .unknown
        }
    }
}

/// What the menu bar says about Lint's local model.
public enum LocalModelActivity: Equatable, Sendable {
    case notLoaded
    case loading
    case running
    /// The server is up but released the model's memory; the next request loads it again.
    case idle
    case restarting
    case stopping
    case failed(String)
    /// A model download in progress, from looking at the disk to installing the verified files.
    case downloading(ModelDownloadState)

    public static func resolve(
        serverStatus: LocalServerStatus, sleep: LocalModelSleepState, isRestarting: Bool,
        download: ModelDownloadState = .idle
    ) -> LocalModelActivity {
        if isRestarting { return .restarting }
        if download.isActive { return .downloading(download) }
        switch serverStatus {
        case .stopped:
            // A failed download is why nothing runs: say so until the next attempt.
            if case .failed(let error) = download { return .failed(error.localizedDescription) }
            return .notLoaded
        case .starting: return .loading
        case .stopping: return .stopping
        case .failed(let reason): return .failed(reason)
        case .running:
            switch sleep {
            case .asleep: return .idle
            case .waking: return .loading
            case .awake, .unknown: return .running
            }
        }
    }
}

/// The process side of the local server, behind a protocol so the setup logic is tested without
/// starting a real llama-server.
@MainActor
public protocol LocalServerControlling: AnyObject {
    var status: LocalServerStatus { get }
    /// The last lines llama-server printed when it failed (bounded), for diagnostics only.
    var logTail: String { get }

    /// Whether an authenticated child is available. The client still verifies the listener
    /// immediately before each request, including after waking from idle.
    func isReadyForInference(port: Int) async -> Bool
    /// Read the sleep state without waking the model or resetting the idle timer.
    func isSleeping(port: Int) async -> Bool?
    /// A stop invalidates starts whose arguments were prepared before it.
    var startGeneration: UInt64 { get }
    /// Launches `plan` and waits until it is healthy, unless something already is on `port`.
    /// - Returns: `true` if a new process was launched.
    @discardableResult
    func start(plan: LlamaServerLaunchPlan, port: Int, generation: UInt64) async throws -> Bool
    /// Stops only the process Lint started and returns a message for the UI.
    @discardableResult
    func stop(port: Int) -> String
    func stopIfStartedByUs()
    /// Waits only for an owned process already asked to stop. A timeout must retain ownership.
    func waitForManagedStop(timeout: Duration) async throws -> Bool
    func refreshStatus(port: Int) async
}

import Foundation
import Observation

public protocol LlamaRuntimeResolving: Sendable {
    func resolve(source: LocalRuntimeSource, customPath: String) -> LlamaRuntimeStatus
}

extension LlamaRuntimeResolver: LlamaRuntimeResolving {}

/// Where local AI stands, for the setup screen and the settings page.
public enum LocalAISetupState: Equatable, Sendable {
    case checking
    /// No usable llama.cpp runtime (normally only a damaged install, or a bad custom path).
    case runtimeMissing
    /// A runtime is there but cannot be trusted or used; the reason is for diagnostics.
    case runtimeInvalid(String)
    /// The model has not been downloaded yet. The normal state right after installing Lint.
    case modelMissing
    /// `downloadState` has the details (progress, verifying, installing).
    case modelDownloading
    case modelInvalid(String)
    /// Runtime and model are ready; the server is not running.
    case serverStopped
    case serverStarting
    case serverStopping
    case serverReady
    /// The server could not be started; the message is safe to show.
    case failed(String)
}

/// Owns the local-AI setup flow: it looks at the runtime, the model, the server and the
/// Accessibility permission, and performs the user's choices (download, start, stop, remove). The
/// UI only observes it and calls these methods; nothing in a view touches files, downloads or
/// processes.
@MainActor
@Observable
public final class LocalAISetupCoordinator {
    @ObservationIgnored private let configurationProvider: () -> LocalAIConfiguration
    @ObservationIgnored private let resolver: any LlamaRuntimeResolving
    @ObservationIgnored private let models: LocalModelManager
    @ObservationIgnored private let downloader: ModelDownloadManager
    @ObservationIgnored private let server: any LocalServerControlling
    @ObservationIgnored private let rewriter: ModelFileRewriter
    @ObservationIgnored private let settleDelay: Duration
    @ObservationIgnored private var rewriteTask: Task<Void, Never>?
    @ObservationIgnored private var installTask: Task<Void, Never>?
    @ObservationIgnored private var installGeneration = 0
    @ObservationIgnored private var serverGeneration: UInt64 = 0
    @ObservationIgnored private var launchedIdleSeconds: Int?
    @ObservationIgnored private var sleepRevision: UInt64 = 0
    @ObservationIgnored private var sleepCheck: Task<Void, Never>?
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    public private(set) var managedServerNeeded = true

    public private(set) var hasChecked = false
    public private(set) var runtime: LlamaRuntimeStatus = .missing(source: .automatic)
    public private(set) var model: LocalModelStatus = .notInstalled
    /// Bytes of an unfinished download that a retry would continue from.
    public private(set) var partialBytes: Int64 = 0
    public private(set) var downloadState: ModelDownloadState = .idle
    /// Every catalog model that is completely installed, so the picker can say which of the others
    /// would need a download. Switching back to one of these never downloads anything again.
    public private(set) var installedModelIDs: Set<String> = []
    public private(set) var serverStatus: LocalServerStatus = .stopped
    /// Whether the running server holds its model; kept up to date by `refreshServerActivity()`.
    public private(set) var modelSleep: LocalModelSleepState = .unknown
    public private(set) var isRestarting = false
    public private(set) var serverLogTail = ""
    public private(set) var accessibilityTrusted: Bool

    public init(
        configuration: @escaping () -> LocalAIConfiguration,
        resolver: any LlamaRuntimeResolving = LlamaRuntimeResolver(),
        models: LocalModelManager = LocalModelManager(),
        downloader: ModelDownloadManager = ModelDownloadManager(),
        server: any LocalServerControlling,
        rewriter: ModelFileRewriter = ModelFileRewriter(),
        accessibilityTrusted: Bool = false,
        settleDelay: Duration = .milliseconds(400)
    ) {
        self.configurationProvider = configuration
        self.resolver = resolver
        self.models = models
        self.downloader = downloader
        self.server = server
        self.rewriter = rewriter
        self.accessibilityTrusted = accessibilityTrusted
        self.settleDelay = settleDelay
    }

    public var configuration: LocalAIConfiguration { configurationProvider() }
    public var paths: LocalAIPaths { models.paths }

    // MARK: - State

    public var state: LocalAISetupState {
        guard hasChecked else { return .checking }
        switch runtime {
        case .missing: return .runtimeMissing
        case .invalid(_, let reason): return .runtimeInvalid(reason)
        case .ready: break
        }
        if configuration.modelSource == .managed {
            if downloadState.isActive { return .modelDownloading }
            switch model {
            case .notInstalled: return .modelMissing
            case .invalid(let reason): return .modelInvalid(reason)
            case .installed: break
            }
        }
        switch serverStatus {
        case .running: return .serverReady
        case .starting: return .serverStarting
        case .stopping: return .serverStopping
        case .failed(let message): return .failed(message)
        case .stopped: return .serverStopped
        }
    }

    public var activity: LocalModelActivity {
        .resolve(serverStatus: serverStatus, sleep: modelSleep, isRestarting: isRestarting, download: downloadState)
    }

    public var runtimeReady: Bool { runtime.isReady }

    public var modelReady: Bool {
        if configuration.modelSource == .custom { return true }
        if case .installed = model { return true }
        return false
    }

    /// The runtime or the model still needs attention: the setup screen has something to do.
    public var needsSetup: Bool { hasChecked && !(runtimeReady && modelReady) }

    /// Everything the setup screen covers is done: local AI works and Lint may read text.
    public var isSetupComplete: Bool { state == .serverReady && accessibilityTrusted }

    public func setAccessibilityTrusted(_ trusted: Bool) {
        if accessibilityTrusted != trusted { accessibilityTrusted = trusted }
    }

    // MARK: - Checking

    public func serverStatusChanged(_ status: LocalServerStatus) {
        serverStatus = status
        serverLogTail = server.logTail
        modelSleep = .unknown
        if case .running = status { scheduleSleepCheck() } else { sleepCheck?.cancel() }
    }

    /// Also called for warm-up and prefetch. Reading /props must not extend the idle deadline.
    public func inferenceStarted() {
        guard case .running = serverStatus else { return }
        if modelSleep == .asleep { modelSleep = .waking }
        scheduleSleepCheck()
    }

    private func scheduleSleepCheck() {
        sleepRevision &+= 1
        sleepCheck?.cancel()
        let idle = launchedIdleSeconds ?? configuration.idleSleepSeconds
        guard idle > 0 || modelSleep == .waking else { return }
        let deadline = ContinuousClock.now + .seconds(Double(idle) + 1)
        sleepCheck = Task { [weak self] in
            while self?.modelSleep == .waking {
                guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
                await self?.refreshServerActivity()
            }
            // Generation can end later than the request started. Recheck only after the
            // earliest possible sleep, and stop when the model sleeps or lacks /props.
            guard idle > 0, (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
            while !Task.isCancelled {
                await self?.refreshServerActivity()
                guard self?.modelSleep == .awake else { return }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    /// Looks at the runtime, the model and the server again. Cheap; never downloads or starts anything.
    public func refresh() async {
        let configuration = self.configuration
        // Checking the runtime's signatures reads ~24 MB the first time; keep that off the main thread.
        let resolver = self.resolver
        runtime = await Task.detached(priority: .userInitiated) {
            resolver.resolve(source: configuration.runtimeSource, customPath: configuration.customBinaryPath)
        }.value
        model = models.status(of: configuration.managedModel)
        partialBytes = models.partialDownloadBytes(of: configuration.managedModel)
        var candidates = ModelCatalog.all
        if !candidates.contains(where: { $0.id == configuration.managedModel.id }) {
            candidates.append(configuration.managedModel)
        }
        installedModelIDs = Set(candidates.filter {
            if $0.id == configuration.managedModel.id, case .installed = model { return true }
            if case .installed = models.status(of: $0) { return true }
            return false
        }.map(\.id))
        await server.refreshStatus(port: configuration.port)
        serverStatus = server.status
        serverLogTail = server.logTail
        hasChecked = true
    }

    /// Looks at the server only, for the menu bar: whether it runs and whether its model is asleep.
    /// Cheaper than `refresh()` (no runtime signatures, no model files), and it never wakes the model.
    public func refreshServerActivity() async {
        let port = configuration.port
        await server.refreshStatus(port: port)
        serverStatus = server.status
        if case .running = serverStatus {
            let revision = sleepRevision
            let status = serverStatus
            let sleeping = await server.isSleeping(port: port)
            guard !Task.isCancelled, revision == sleepRevision, serverStatus == status, port == configuration.port else { return }
            modelSleep = modelSleep.updated(isSleeping: sleeping)
        } else {
            modelSleep = .unknown
        }
    }

    // MARK: - Model

    /// Starts the download for the managed model. Only ever called from a user's click.
    public func installModel() {
        guard installTask == nil else { return }
        let descriptor = configuration.managedModel
        installGeneration += 1
        let generation = installGeneration
        downloadState = .checking
        DiagnosticLog.shared.log("model", "download start \(descriptor.id)")
        installTask = Task { [weak self] in
            guard let coordinator = self else { return }
            let final = await coordinator.downloader.install(descriptor) { [weak coordinator] state in
                Task { @MainActor in coordinator?.applyProgress(state, generation: generation) }
            }
            await coordinator.finishInstall(final, generation: generation)
        }
    }

    /// Stops the download; what was downloaded is kept so a retry continues from there.
    public func cancelInstall() {
        installTask?.cancel()
    }

    private func applyProgress(_ state: ModelDownloadState, generation: Int) {
        // Progress can arrive after the task already reported its final state; never let it overwrite that.
        guard generation == installGeneration, installTask != nil, state.isActive else { return }
        downloadState = state
    }

    private func finishInstall(_ final: ModelDownloadState, generation: Int) async {
        guard generation == installGeneration else { return }
        // `state` reads the model that `refresh` looks at: say how the install ended only after it, or
        // the model shows as missing for a moment after it was installed (a slow CI runner saw that).
        await refresh()
        guard generation == installGeneration else { return }
        installTask = nil
        downloadState = final
        if case .failed(let error) = final {
            DiagnosticLog.shared.log("model", "download failed \(DiagnosticLog.describe(error))")
        } else {
            DiagnosticLog.shared.log("model", "download ended \(final)")
        }
        if case .installed = final, managedServerNeeded, configuration.autoStart, state == .serverStopped {
            try? await startServer() // a failure is reflected in `state`
        }
    }

    /// Called after the selected managed model changed. The running server is loaded with the old
    /// model, so it is stopped; nothing is deleted and a model that is already installed is never
    /// downloaded again. The new model starts when it is ready and auto-start is on.
    public func managedModelChanged() async {
        let generation = serverGeneration
        cancelInstall()
        await installTask?.value
        guard managedServerNeeded, generation == serverGeneration else { return }
        // How the last download ended (a failure too) was about the other model.
        downloadState = .idle
        server.stopIfStartedByUs()
        _ = try? await server.waitForManagedStop(timeout: .seconds(5))
        guard managedServerNeeded, generation == serverGeneration else { return }
        await refresh()
        if managedServerNeeded, generation == serverGeneration, configuration.autoStart, state == .serverStopped {
            try? await startServer() // a failure is reflected in `state`
        }
    }

    /// A managed model picked from the menu bar is used from now on. When it replaced another one the
    /// server is switched as in `managedModelChanged()`; otherwise it is started if it is stopped and
    /// auto-start is on. One that is not installed is downloaded (the user agreed to its size first),
    /// and started when it is in, as after any download.
    public func useManagedModel(changed: Bool) async {
        let generation = serverGeneration
        if changed {
            await managedModelChanged()
        } else {
            await refresh()
            if managedServerNeeded, generation == serverGeneration, configuration.autoStart, state == .serverStopped {
                try? await startServer() // a failure is reflected in `state`
            }
        }
        guard managedServerNeeded, generation == serverGeneration else { return }
        switch model {
        case .notInstalled, .invalid: installModel()
        case .installed: break
        }
    }

    /// Whether `descriptor` is completely installed. Cheap (file sizes and a GGUF header), so the menu
    /// can ask each time it opens, also before local AI was ever checked.
    public func isInstalled(_ descriptor: ModelDescriptor) -> Bool {
        if case .installed = models.status(of: descriptor) { return true }
        return false
    }

    /// Deletes the managed model and any unfinished download of it.
    public func removeModel() async {
        let descriptor = configuration.managedModel
        cancelInstall()
        await installTask?.value
        // A rewrite can still be replacing shards in the installation directory.
        await rewriteTask?.value
        guard descriptor == configuration.managedModel else { return }
        stopManagedServer()
        do {
            try models.remove(descriptor)
        } catch {
            downloadState = .failed(.filesystem(error.localizedDescription))
        }
        if downloadState == .installed || downloadState == .cancelled { downloadState = .idle }
        await refresh()
    }

    // MARK: - Server

    /// Makes sure the server answers, starting it if allowed. This is what a request calls: when local
    /// AI is not set up it throws a `LocalAIError` with a friendly message, never a connection error.
    public func ensureServerRunning() async throws {
        let generation = serverGeneration
        try checkServerDemand(generation)
        let stopped = try await server.waitForManagedStop(timeout: .seconds(5))
        try checkServerDemand(generation)
        guard stopped else { throw LocalAIError.serverStopping }
        let configuration = self.configuration
        let ready = await server.isReadyForInference(port: configuration.port)
        try checkServerDemand(generation)
        if ready {
            if case .running = serverStatus {} else {
                await server.refreshStatus(port: configuration.port)
                try checkServerDemand(generation)
                serverStatus = server.status
            }
            return
        }
        // A cancelled task's health check fails without asking the server: that says nothing about it.
        try Task.checkCancellation()
        guard configuration.autoStart else { throw LocalAIError.serverNotRunning(port: configuration.port) }
        try await launch(configuration, generation: generation)
    }

    public func startServer() async throws {
        try await launch(configuration, generation: serverGeneration)
    }

    public func restartServer() async throws {
        try checkServerDemand(serverGeneration)
        stopManagedServer()
        let generation = serverGeneration
        try checkServerDemand(generation)
        isRestarting = true
        defer { if generation == serverGeneration { isRestarting = false } }
        let configuration = self.configuration
        try await launch(configuration, generation: generation)
    }

    @discardableResult
    public func stopServer() async -> String {
        serverGeneration &+= 1
        let message = server.stop(port: configuration.port)
        // Give the process a moment to release the port.
        try? await Task.sleep(for: settleDelay)
        await refresh()
        return message
    }

    /// Explicit non-local sources suppress every automatic launch, including a completed download.
    /// Automatic stays enabled because individual requests may still need the local fallback.
    public func setManagedServerNeeded(_ needed: Bool) {
        guard managedServerNeeded != needed else { return }
        managedServerNeeded = needed
        serverGeneration &+= 1
        if !needed { stopManagedServer() }
    }

    /// Automatic may release the local process for one Apple request without disabling fallback.
    public func releaseForAppleIntelligence() {
        stopManagedServer()
    }

    /// Stops only the owned process, including one still loading. Timeout keeps it visibly stopping.
    public func stopManagedServer() {
        serverGeneration &+= 1
        isRestarting = false
        server.stopIfStartedByUs()
        serverStatus = server.status
        modelSleep = .unknown
        guard serverStatus == .stopping else { return }
        stopTask?.cancel()
        stopTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stopped = try await self.server.waitForManagedStop(timeout: .seconds(5))
                self.serverStatus = self.server.status
                if !stopped { DiagnosticLog.shared.log("server", "owned process still stopping after 5 seconds") }
            } catch is CancellationError {
            } catch {
                DiagnosticLog.shared.log("server", "stop wait failed \(DiagnosticLog.describe(error))")
            }
        }
    }

    private func checkServerDemand(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard managedServerNeeded, generation == serverGeneration else { throw CancellationError() }
    }

    private func launch(_ configuration: LocalAIConfiguration, generation: UInt64) async throws {
        try checkServerDemand(generation)
        let startGeneration = server.startGeneration
        let stopped = try await server.waitForManagedStop(timeout: .seconds(5))
        try checkServerDemand(generation)
        guard stopped else { throw LocalAIError.serverStopping }
        let status = resolver.resolve(source: configuration.runtimeSource, customPath: configuration.customBinaryPath)
        guard case .ready(let location) = status else {
            throw LocalAIError.runtimeUnavailable(status.userMessage ?? "")
        }
        let reference = try configuration.modelReference(using: models).get()
        serverStatus = .starting
        modelSleep = .unknown
        do {
            let plan = configuration.launchPlan(runtime: location, model: reference)
            launchedIdleSeconds = plan.idleSleepSeconds
            try await server.start(plan: plan, port: configuration.port, generation: startGeneration)
            try checkServerDemand(generation)
        } catch {
            try checkServerDemand(generation)
            serverStatus = server.status
            serverLogTail = server.logTail
            throw error
        }
        serverStatus = server.status
        serverLogTail = server.logTail
        if configuration.modelSource == .managed { rewriteManagedModelInBackground(configuration.managedModel) }
    }

    /// Lays the managed model's files out in one piece (see `ModelFileRewriter`), once per file: the
    /// first time after a download or an upgrade. It starts once the server has loaded the model, so
    /// nothing waits for it and the bytes are read back from memory. The server keeps the copy it
    /// mapped; its next load (after an idle release, a restart or the next launch) reads the new one.
    /// A failure only costs speed: the file stays as it was, and the next launch tries again.
    private func rewriteManagedModelInBackground(_ model: ModelDescriptor) {
        guard rewriteTask == nil else { return }
        let rewriter = self.rewriter
        let paths = models.paths
        rewriteTask = Task { [weak self] in
            await Task.detached(priority: .utility) { try? rewriter.rewriteIfNeeded(model, in: paths) }.value
            self?.rewriteTask = nil
        }
    }
}

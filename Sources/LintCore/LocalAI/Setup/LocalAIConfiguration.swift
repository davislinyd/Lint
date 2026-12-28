import Foundation

/// Which model the local server loads.
public enum LocalModelSource: String, Codable, CaseIterable, Sendable, Identifiable {
    /// A model from Lint's catalog, downloaded and verified by Lint into Application Support.
    case managed
    /// Advanced: a Hugging Face `-hf` spec that llama-server resolves (and downloads) itself.
    case custom

    public var id: String { rawValue }
}

/// Why local AI cannot run. `errorDescription` is what a normal user reads; it never shows a raw
/// connection error, and never sends anyone to Homebrew.
public enum LocalAIError: Error, Equatable, LocalizedError, Sendable {
    /// The model has not been installed yet: the normal state on a fresh Mac.
    case notSetUp
    case runtimeUnavailable(String)
    case modelInvalid(String)
    /// Nothing listens on the port and auto-start is off.
    case serverNotRunning(port: Int)
    case serverStopping
    case launchFailed(String)
    case startTimeout(seconds: Int)
    /// The port is already held by a process Lint cannot use.
    case portInUse(port: Int)

    /// Setup (rather than a retry) is what fixes it: the panel offers a "Set Up Local AI" button.
    public var needsSetup: Bool {
        switch self {
        case .notSetUp, .runtimeUnavailable, .modelInvalid: true
        case .serverNotRunning, .serverStopping, .launchFailed, .startTimeout, .portInUse: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .notSetUp:
            return String(localized: "本機 AI 尚未設定。")
        case .runtimeUnavailable(let message):
            return message
        case .modelInvalid:
            return String(localized: "本機 AI 模型不完整或已損毀，請重新下載。")
        case .serverNotRunning(let port):
            return String(localized: "Lint 的本機模型服務未在埠 \(String(port)) 執行。請在模型設定按「啟動」，或開啟「自動啟動」。")
        case .serverStopping:
            return String(localized: "本機 AI 仍在停止中，請稍後重試。")
        case .launchFailed(let message):
            return message
        case .startTimeout(let seconds):
            return String(localized: "等待 llama-server 就緒逾時（\(seconds)s）。首次載入模型會較久，它仍在載入，請稍後再試。")
        case .portInUse(let port):
            return String(localized: "埠 \(String(port)) 已由其他服務使用。請在模型設定改用其他埠後再啟動。")
        }
    }
}

/// Everything about the local server that comes from settings, as plain values.
public struct LocalAIConfiguration: Equatable, Sendable {
    public var runtimeSource: LocalRuntimeSource
    public var customBinaryPath: String
    public var modelSource: LocalModelSource
    /// The catalog model used when `modelSource` is `.managed`.
    public var managedModel: ModelDescriptor
    public var huggingFaceSpec: String
    public var port: Int
    /// Seconds of inactivity after which llama-server releases the model's memory; 0 = never.
    public var idleSleepSeconds: Int
    public var extraArguments: String
    public var autoStart: Bool

    public init(
        runtimeSource: LocalRuntimeSource = .automatic,
        customBinaryPath: String = "",
        modelSource: LocalModelSource = .managed,
        managedModel: ModelDescriptor = ModelCatalog.recommended,
        huggingFaceSpec: String = ModelCatalog.recommended.huggingFaceSpec,
        port: Int = 8000,
        idleSleepSeconds: Int = IdleSleepOption.default.seconds,
        extraArguments: String = "",
        autoStart: Bool = true
    ) {
        self.runtimeSource = runtimeSource
        self.customBinaryPath = customBinaryPath
        self.modelSource = modelSource
        self.managedModel = managedModel
        self.huggingFaceSpec = huggingFaceSpec
        self.port = port
        self.idleSleepSeconds = idleSleepSeconds
        self.extraArguments = extraArguments
        self.autoStart = autoStart
    }

    public var effectiveHuggingFaceSpec: String {
        let spec = huggingFaceSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        return spec.isEmpty ? ModelCatalog.recommended.huggingFaceSpec : spec
    }

    /// The model llama-server is started with. A managed model is always passed as a local file
    /// (`-m`), so starting the server never downloads anything.
    public func modelReference(using models: LocalModelManager) -> Result<LocalModelReference, LocalAIError> {
        switch modelSource {
        case .custom:
            return .success(.huggingFace(effectiveHuggingFaceSpec))
        case .managed:
            switch models.status(of: managedModel) {
            case .installed(let file): return .success(.file(file))
            case .notInstalled: return .failure(.notSetUp)
            case .invalid(let reason): return .failure(.modelInvalid(reason))
            }
        }
    }

    /// The tuning Lint applies. A model it manages brings its own; an advanced `-hf` model is
    /// unknown, so it gets Lint's neutral one.
    public var runtimeProfile: ModelRuntimeProfile {
        modelSource == .managed ? managedModel.runtimeProfile : .unknownModel
    }

    public func launchPlan(runtime: LlamaRuntimeLocation, model: LocalModelReference) -> LlamaServerLaunchPlan {
        LlamaServerLaunchPlan.make(
            runtime: runtime.binaryURL, model: model, port: port,
            profile: runtimeProfile, idleSleepSeconds: idleSleepSeconds, extraArguments: extraArguments,
            alias: modelSource == .managed ? managedModel.id : effectiveHuggingFaceSpec,
            lockDownCORS: runtime.origin == .bundled
        )
    }
}

/// One-time choice, on the first launch that knows about managed models, between the two model sources
/// for a user who already has a setting.
public enum LocalModelMigration {
    public struct Result: Equatable, Sendable {
        public var source: LocalModelSource
        public var managedModelID: String
    }

    /// The default before Gemma 4. It is no longer in the catalog, so a setting that still holds it was
    /// never a choice: it moves to the recommended model instead of being kept as a custom one.
    public static let retiredDefaultSpec = "Qwen/Qwen2.5-7B-Instruct-GGUF:q4_k_m"

    /// The managed default before Gemma 4 E4B.
    public static let previousDefaultID = "gemma-4-12b-it-qat-q4_0"

    /// Every install since managed models existed has the default of its day stored as its model,
    /// whether or not it ever downloaded it. So a stored Gemma 12B id says nothing about a choice.
    /// What does is the file:
    ///
    /// - Gemma 12B on disk, complete or partly downloaded: the user has it and stays on it.
    /// - No Gemma 12B anywhere: nothing to keep, so the install is pointed at the recommended model,
    ///   exactly like a new one. Nothing is downloaded; the setup screen offers the smaller model.
    ///
    /// Any other id — a model the user picked, or a custom `-hf` source — is left alone.
    /// - Returns: the id to store instead, or nil to leave the setting as it is.
    public static func migrateUninstalledPreviousDefault(
        storedID: String?,
        source: LocalModelSource,
        hasLocalCopy: (ModelDescriptor) -> Bool,
        catalog: [ModelDescriptor] = ModelCatalog.all
    ) -> String? {
        guard source == .managed, storedID == previousDefaultID,
              let previous = catalog.first(where: { $0.id == previousDefaultID }),
              let recommended = catalog.first(where: \.recommended), recommended.id != previousDefaultID,
              !hasLocalCopy(previous)
        else { return nil }
        return recommended.id
    }

    public static func isRetiredDefault(_ spec: String?) -> Bool {
        (spec ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == retiredDefaultSpec.lowercased()
    }

    /// - A new user (no stored model), or one still on the retired default: managed, recommended model.
    /// - A catalog spec and the model is not in the Hugging Face cache: managed, so Lint installs it.
    /// - A catalog spec and the model is already in the cache: keep using it as before (custom
    ///   `-hf`), so an existing setup keeps working without a second download; switching to
    ///   the managed model stays one click in Settings.
    /// - Any other spec: the user's own choice, kept as custom.
    public static func migrate(
        storedSpec: String?,
        hasCompleteHuggingFaceCopy: (ModelDescriptor) -> Bool,
        catalog: [ModelDescriptor] = ModelCatalog.all
    ) -> Result {
        let spec = (storedSpec ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let recommended = ModelCatalog.recommended
        if spec.isEmpty || isRetiredDefault(spec) { return Result(source: .managed, managedModelID: recommended.id) }
        guard let match = catalog.first(where: { $0.huggingFaceSpec.lowercased() == spec.lowercased() }) else {
            return Result(source: .custom, managedModelID: recommended.id)
        }
        return hasCompleteHuggingFaceCopy(match)
            ? Result(source: .custom, managedModelID: match.id)
            : Result(source: .managed, managedModelID: match.id)
    }
}

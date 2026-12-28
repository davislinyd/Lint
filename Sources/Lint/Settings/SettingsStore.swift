import Foundation
import LintCore
import Observation

/// UI language. Bundles resolve their language from `AppleLanguages` once at launch,
/// so a change only takes effect after a restart.
/// Declared in the menu's order: the system first, then the English names alphabetically.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case en
    case indonesian = "id"
    case ja
    case ko
    case ptBR = "pt-BR"
    case zhHans = "zh-Hans"
    case th
    case zhHant = "zh-Hant"
    case vi

    var id: String { rawValue }

    /// nil → follow the system language.
    var languageCode: String? {
        self == .system ? nil : rawValue
    }

    /// What the menu calls it, in English whatever the interface language; nil for `system`.
    var englishName: String? {
        switch self {
        case .system: nil
        case .en: "English"
        case .indonesian: "Indonesian"
        case .ja: "Japanese"
        case .ko: "Korean"
        case .ptBR: "Portuguese (Brazil)"
        case .zhHans: "Simplified Chinese"
        case .th: "Thai"
        case .zhHant: "Traditional Chinese"
        case .vi: "Vietnamese"
        }
    }
}

@MainActor
@Observable
final class SettingsStore {
    private enum Keys {
        static let retiredSourceNotice = "app.lint.retiredSourceNotice"
        static let provider = "app.lint.providerKind"
        static let appLanguage = "app.lint.appLanguage"
        static let translationLanguage = "app.lint.translationLanguage"
        static let customPrompt = "app.lint.customPrompt"
        static let lastMode = "app.lint.lastMode"
        static let mixedTextHandling = "app.lint.mixedTextHandling"
        static let migratedMenuTones = "app.lint.migratedMenuTones"
        static let proofreadTone = "app.lint.lastTone.proofread"
        static let translateTone = "app.lint.lastTone.translate"
        static let reasoningEffort = "app.lint.reasoningEffort"
        static let autoSuggestOnSelection = "app.lint.autoSuggestOnSelection"
        static let liveWatchWhileTyping = "app.lint.liveWatchWhileTyping"
        static let showReadyChipNearField = "app.lint.showReadyChipNearField"
        static let livePanelOutput = "app.lint.livePanelOutput"
        /// On-disk key. The name stays so a switch that is already on stays on.
        static let memoryEnabled = "app.lint.learning.enabled"
        static let observationEnabled = "app.lint.observation.enabled"
        static let localServerAutoStart = "app.lint.localServer.autoStart"
        static let localServerBinaryPath = "app.lint.localServer.binaryPath"
        static let localRuntimeSource = "app.lint.localServer.runtimeSource"
        static let migratedBundledRuntime = "app.lint.localServer.migratedBundledRuntime"
        static let localModelSource = "app.lint.localServer.modelSource"
        static let localManagedModelID = "app.lint.localServer.managedModelID"
        static let migratedManagedModel = "app.lint.localServer.migratedManagedModel"
        static let migratedOffRetiredDefault = "app.lint.localServer.migratedOffRetiredDefault"
        static let migratedWritingTone = "app.lint.migratedWritingTone"
        static let migratedWritingEngine = "app.lint.migratedWritingEngine"
        static let localAISetupDeferred = "app.lint.localAI.setupDeferred"
        /// Legacy: the `-hf` spec now lives in `model(.localLlama)`; only read by the migration.
        static let localServerHFModel = "app.lint.localServer.hfModel"
        static let localServerPort = "app.lint.localServer.port"
        static let localServerExtraArgs = "app.lint.localServer.extraArgs"
        static let localServerIdleSleep = "app.lint.localServer.idleSleepSeconds"
        static let updateMode = "app.lint.update.mode"
        static let updateFrequency = "app.lint.update.frequency"
        static let migratedManagedTuning = "app.lint.localServer.migratedManagedTuning"
        static let migratedUninstalledDefault = "app.lint.localServer.migratedUninstalledDefault"
        static let systemPromptOverrides = "app.lint.systemPromptOverrides"
        static func model(_ kind: ProviderKind) -> String { "app.lint.model.\(kind.rawValue)" }
    }

    private let defaults: UserDefaults

    var providerKind: ProviderKind {
        didSet { defaults.set(providerKind.rawValue, forKey: Keys.provider) }
    }
    var localHFModel: String {
        didSet { defaults.set(localHFModel, forKey: Keys.model(.localLlama)) }
    }
    var showRetiredSourceNotice: Bool {
        didSet { defaults.set(showRetiredSourceNotice, forKey: Keys.retiredSourceNotice) }
    }
    var customPrompt: String {
        didSet {
            defaults.set(customPrompt, forKey: Keys.customPrompt)
            if customPrompt != oldValue { promptsChanged() }
        }
    }
    var appLanguage: AppLanguage {
        didSet {
            defaults.set(appLanguage.rawValue, forKey: Keys.appLanguage)
            // `array(forKey: "AppleLanguages")` falls through to the system value, so the choice
            // is kept under our own key and only mirrored into the app domain here.
            if let code = appLanguage.languageCode {
                defaults.set([code], forKey: "AppleLanguages")
            } else {
                defaults.removeObject(forKey: "AppleLanguages")
            }
        }
    }
    /// The choice in effect for this run; differs from `appLanguage` once a restart is pending.
    let launchAppLanguage: AppLanguage
    /// What a translation and the reading aid under a suggestion are written in.
    var translationLanguage: TranslationLanguage {
        didSet { defaults.set(translationLanguage.rawValue, forKey: Keys.translationLanguage) }
    }
    /// Whether a tone that writes English from Chinese also does so for mixed Chinese and English text.
    var mixedTextHandling: MixedTextHandling {
        didSet { defaults.set(mixedTextHandling.rawValue, forKey: Keys.mixedTextHandling) }
    }
    private let sourcePrompts: SourcePromptOverrides
    private(set) var promptRevision: UInt64 = 0
    var onPromptsChanged: (() -> Void)?
    var lastMode: WritingMode {
        didSet { defaults.set(lastMode.rawValue, forKey: Keys.lastMode) }
    }
    /// The tone each task remembers for itself; a custom prompt has none.
    var tones: WritingToneMemory {
        didSet {
            defaults.set(tones.tone(for: .proofread).rawValue, forKey: Keys.proofreadTone)
            defaults.set(tones.tone(for: .translate).rawValue, forKey: Keys.translateTone)
        }
    }
    var reasoningEffort: ReasoningEffort {
        didSet { defaults.set(reasoningEffort.rawValue, forKey: Keys.reasoningEffort) }
    }
    var autoSuggestOnSelection: Bool {
        didSet {
            defaults.set(autoSuggestOnSelection, forKey: Keys.autoSuggestOnSelection)
            onCaptureWatchChanged?()
        }
    }
    var liveWatchWhileTyping: Bool {
        didSet {
            defaults.set(liveWatchWhileTyping, forKey: Keys.liveWatchWhileTyping)
            onCaptureWatchChanged?()
        }
    }
    /// When false, live-watch still prefetches but does not float a chip over the editor.
    var showReadyChipNearField: Bool {
        didSet { defaults.set(showReadyChipNearField, forKey: Keys.showReadyChipNearField) }
    }
    var livePanelOutput: Bool {
        didSet { defaults.set(livePanelOutput, forKey: Keys.livePanelOutput) }
    }
    /// Memory is opt-in; while off, nothing is recorded and prompts are untouched.
    var memoryEnabled: Bool {
        didSet { defaults.set(memoryEnabled, forKey: Keys.memoryEnabled) }
    }
    /// Observation mode follows a suggestion to the text that is sent. Opt-in, and it only does
    /// anything while memory is on.
    var observationEnabled: Bool {
        didSet { defaults.set(observationEnabled, forKey: Keys.observationEnabled) }
    }
    /// With the local llama.cpp provider, launch llama-server if nothing is listening.
    var localServerAutoStart: Bool {
        didSet { defaults.set(localServerAutoStart, forKey: Keys.localServerAutoStart) }
    }
    /// Automatic (Lint's bundled runtime) or a custom `llama-server` path.
    var localRuntimeSource: LocalRuntimeSource {
        didSet { defaults.set(localRuntimeSource.rawValue, forKey: Keys.localRuntimeSource) }
    }
    /// A model Lint downloads and verifies itself, or (advanced) a Hugging Face `-hf` spec.
    var localModelSource: LocalModelSource {
        didSet { defaults.set(localModelSource.rawValue, forKey: Keys.localModelSource) }
    }
    var localManagedModelID: String {
        didSet { defaults.set(localManagedModelID, forKey: Keys.localManagedModelID) }
    }
    /// The user chose "Later" on the first-run setup screen: do not open it by itself again.
    var localAISetupDeferred: Bool {
        didSet { defaults.set(localAISetupDeferred, forKey: Keys.localAISetupDeferred) }
    }
    /// Only used when `localRuntimeSource` is `.custom`.
    var localServerBinaryPath: String {
        didSet { defaults.set(localServerBinaryPath, forKey: Keys.localServerBinaryPath) }
    }
    var localServerPort: Int {
        didSet { defaults.set(localServerPort, forKey: Keys.localServerPort) }
    }
    /// Only what the user typed. Lint's own tuning is not in here any more (see
    /// `LlamaServerLaunchPlan`); whatever is set here overrides it.
    var localServerExtraArgs: String {
        didSet { defaults.set(localServerExtraArgs, forKey: Keys.localServerExtraArgs) }
    }
    /// After this long with no suggestion, llama-server releases the model's memory. The process
    /// stays up; the next suggestion loads the model again.
    var localServerIdleSleep: IdleSleepOption {
        didSet { defaults.set(localServerIdleSleep.seconds, forKey: Keys.localServerIdleSleep) }
    }
    var updateMode: UpdateMode {
        didSet {
            defaults.set(updateMode.rawValue, forKey: Keys.updateMode)
            onUpdatePreferenceChanged?()
        }
    }
    var updateFrequency: UpdateCheckFrequency {
        didSet {
            defaults.set(updateFrequency.rawValue, forKey: Keys.updateFrequency)
            onUpdatePreferenceChanged?()
        }
    }
    /// Set by the app after init. `didSet` above does not run while this store is being created.
    var onUpdatePreferenceChanged: (() -> Void)?
    /// Start or stop background Accessibility polling when a watch toggle changes.
    var onCaptureWatchChanged: (() -> Void)?

    static let defaultLocalHFModel = ModelCatalog.recommended.huggingFaceSpec

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // First, before any other migration writes a setting: afterwards every install looks old.
        if !defaults.bool(forKey: Keys.migratedWritingEngine) {
            Self.migrateToWritingEngine(defaults)
            defaults.set(true, forKey: Keys.migratedWritingEngine)
        }
        if let replacement = WritingEngineMigration.replacingRetiredProvider(defaults.string(forKey: Keys.provider)) {
            defaults.set(true, forKey: Keys.retiredSourceNotice)
            defaults.set(replacement.rawValue, forKey: Keys.provider)
        }
        showRetiredSourceNotice = defaults.bool(forKey: Keys.retiredSourceNotice)
        if defaults.string(forKey: Keys.model(.localLlama)) == nil,
           let legacySpec = defaults.string(forKey: Keys.localServerHFModel) {
            defaults.set(legacySpec, forKey: Keys.model(.localLlama))
        }
        if !defaults.bool(forKey: Keys.migratedBundledRuntime) {
            Self.migrateToBundledRuntime(defaults)
            defaults.set(true, forKey: Keys.migratedBundledRuntime)
        }
        if !defaults.bool(forKey: Keys.migratedManagedModel) {
            Self.migrateToManagedModel(defaults)
            defaults.set(true, forKey: Keys.migratedManagedModel)
        }
        if !defaults.bool(forKey: Keys.migratedOffRetiredDefault) {
            Self.migrateOffRetiredDefault(defaults)
            defaults.set(true, forKey: Keys.migratedOffRetiredDefault)
        }
        if !defaults.bool(forKey: Keys.migratedUninstalledDefault) {
            Self.migrateUninstalledPreviousDefault(defaults)
            defaults.set(true, forKey: Keys.migratedUninstalledDefault)
        }
        if !defaults.bool(forKey: Keys.migratedManagedTuning) {
            Self.migrateToManagedTuning(defaults)
            defaults.set(true, forKey: Keys.migratedManagedTuning)
        }
        if !defaults.bool(forKey: Keys.migratedWritingTone) {
            Self.migrateToWritingTone(defaults)
            defaults.set(true, forKey: Keys.migratedWritingTone)
        }
        // The stored tones need nothing: `WritingToneMemory` reads an old tone as its menu tone.
        if !defaults.bool(forKey: Keys.migratedMenuTones) {
            if let overrides = defaults.dictionary(forKey: Keys.systemPromptOverrides) as? [String: String] {
                defaults.set(WritingSettingsMigration.migrateRetiredToneOverrides(overrides), forKey: Keys.systemPromptOverrides)
            }
            defaults.set(true, forKey: Keys.migratedMenuTones)
        }
        providerKind = ProviderKind(rawValue: defaults.string(forKey: Keys.provider) ?? "") ?? .localLlama
        let language = AppLanguage(rawValue: defaults.string(forKey: Keys.appLanguage) ?? "") ?? .system
        appLanguage = language
        launchAppLanguage = language
        translationLanguage = TranslationLanguage(rawValue: defaults.string(forKey: Keys.translationLanguage) ?? "")
            ?? .traditionalChinese
        // Writing all of it in English is what the native speaker tone did with mixed text.
        mixedTextHandling = MixedTextHandling(rawValue: defaults.string(forKey: Keys.mixedTextHandling) ?? "") ?? .toEnglish
        customPrompt = defaults.string(forKey: Keys.customPrompt) ?? ""
        sourcePrompts = SourcePromptOverrides(
            defaults: defaults, legacy: defaults.dictionary(forKey: Keys.systemPromptOverrides) as? [String: String] ?? [:]
        )
        lastMode = LegacyWritingMode.resolve(defaults.string(forKey: Keys.lastMode) ?? "")?.mode ?? .proofread
        tones = WritingToneMemory(
            // Never picked: the task's default. A tone the user picked, preserve included, stays.
            proofread: WritingTone(rawValue: defaults.string(forKey: Keys.proofreadTone) ?? "") ?? WritingMode.proofread.defaultTone,
            translate: WritingTone(rawValue: defaults.string(forKey: Keys.translateTone) ?? "") ?? .preserve
        )
        reasoningEffort = ReasoningEffort(rawValue: defaults.string(forKey: Keys.reasoningEffort) ?? "") ?? .low
        if defaults.object(forKey: Keys.autoSuggestOnSelection) == nil {
            autoSuggestOnSelection = true
        } else {
            autoSuggestOnSelection = defaults.bool(forKey: Keys.autoSuggestOnSelection)
        }
        // The observer does not run in init, so a missing key was never toggled. On.
        // A stored bool is the user's choice and stays.
        liveWatchWhileTyping = LiveCheckPolicy.enabledValue(
            stored: defaults.object(forKey: Keys.liveWatchWhileTyping) == nil
                ? nil
                : defaults.bool(forKey: Keys.liveWatchWhileTyping)
        )
        if defaults.object(forKey: Keys.showReadyChipNearField) == nil {
            // Default off: floating chip over composers kept covering text on paste.
            showReadyChipNearField = false
        } else {
            showReadyChipNearField = defaults.bool(forKey: Keys.showReadyChipNearField)
        }
        livePanelOutput = defaults.object(forKey: Keys.livePanelOutput) == nil
            ? true
            : defaults.bool(forKey: Keys.livePanelOutput)
        memoryEnabled = defaults.bool(forKey: Keys.memoryEnabled)
        observationEnabled = defaults.bool(forKey: Keys.observationEnabled)
        if defaults.object(forKey: Keys.localServerAutoStart) == nil {
            localServerAutoStart = true
        } else {
            localServerAutoStart = defaults.bool(forKey: Keys.localServerAutoStart)
        }
        localRuntimeSource =
            LocalRuntimeSource(rawValue: defaults.string(forKey: Keys.localRuntimeSource) ?? "") ?? .automatic
        localServerBinaryPath = defaults.string(forKey: Keys.localServerBinaryPath) ?? ""
        localAISetupDeferred = defaults.bool(forKey: Keys.localAISetupDeferred)
        localModelSource = LocalModelSource(rawValue: defaults.string(forKey: Keys.localModelSource) ?? "") ?? .managed
        localManagedModelID = ModelCatalog.resolveManagedModelID(defaults.string(forKey: Keys.localManagedModelID))
        if defaults.object(forKey: Keys.localServerPort) == nil {
            localServerPort = 8000
        } else {
            localServerPort = defaults.integer(forKey: Keys.localServerPort)
        }
        localServerExtraArgs = defaults.string(forKey: Keys.localServerExtraArgs) ?? ""
        localServerIdleSleep = IdleSleepOption.resolve(
            defaults.object(forKey: Keys.localServerIdleSleep) == nil
                ? nil : defaults.integer(forKey: Keys.localServerIdleSleep)
        )
        updateMode = UpdateMode(rawValue: defaults.string(forKey: Keys.updateMode) ?? "") ?? .manual
        updateFrequency = UpdateCheckFrequency(rawValue: defaults.string(forKey: Keys.updateFrequency) ?? "") ?? .weekly
        localHFModel = defaults.string(forKey: Keys.model(.localLlama)) ?? Self.defaultLocalHFModel
    }

    /// Apple Intelligence and Automatic arrived with this version. Whoever already had a setting keeps
    /// it; only a new install gets `WritingEngineMigration.newInstallDefault`.
    private static func migrateToWritingEngine(_ defaults: UserDefaults) {
        let isNewInstall = !defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("app.lint.") }
        if let kind = WritingEngineMigration.migrate(
            storedProvider: defaults.string(forKey: Keys.provider), isNewInstall: isNewInstall
        ) {
            defaults.set(kind.rawValue, forKey: Keys.provider)
        }
    }

    /// Older versions stored the `llama-server` path they found (usually a Homebrew one). The
    /// known Homebrew defaults now mean "use Lint's own runtime"; any other path was chosen by the
    /// user and stays as a custom setting.
    private static func migrateToBundledRuntime(_ defaults: UserDefaults) {
        let migrated = LocalRuntimeMigration.migrate(storedBinaryPath: defaults.string(forKey: Keys.localServerBinaryPath))
        defaults.set(migrated.source.rawValue, forKey: Keys.localRuntimeSource)
        defaults.set(migrated.customPath, forKey: Keys.localServerBinaryPath)
    }

    /// Older versions had only the `-hf` spec. See `LocalModelMigration` for what happens to it.
    private static func migrateToManagedModel(_ defaults: UserDefaults) {
        let migrated = LocalModelMigration.migrate(
            storedSpec: defaults.string(forKey: Keys.model(.localLlama)),
            hasCompleteHuggingFaceCopy: { HuggingFaceCache.containsCompleteCopy(of: $0) }
        )
        defaults.set(migrated.source.rawValue, forKey: Keys.localModelSource)
        defaults.set(migrated.managedModelID, forKey: Keys.localManagedModelID)
    }

    /// The Qwen default was replaced by Gemma 4: a setting still pointing at it moves to the managed model.
    private static func migrateOffRetiredDefault(_ defaults: UserDefaults) {
        guard LocalModelMigration.isRetiredDefault(defaults.string(forKey: Keys.model(.localLlama))) else { return }
        defaults.set(LocalModelSource.managed.rawValue, forKey: Keys.localModelSource)
        defaults.set(ModelCatalog.recommended.id, forKey: Keys.localManagedModelID)
        defaults.removeObject(forKey: Keys.model(.localLlama))
    }

    /// Gemma 4 E4B replaced Gemma 4 12B as the default. An install that never downloaded 12B only had
    /// it stored as the old default, so it moves to the new one; one that has 12B on disk keeps it
    /// (see `LocalModelMigration.migrateUninstalledPreviousDefault`). Nothing is downloaded.
    private static func migrateUninstalledPreviousDefault(_ defaults: UserDefaults) {
        let source = LocalModelSource(rawValue: defaults.string(forKey: Keys.localModelSource) ?? "") ?? .managed
        let models = LocalModelManager()
        if let id = LocalModelMigration.migrateUninstalledPreviousDefault(
            storedID: defaults.string(forKey: Keys.localManagedModelID),
            source: source,
            hasLocalCopy: { models.hasLocalCopy(of: $0) }
        ) {
            defaults.set(id, forKey: Keys.localManagedModelID)
        }
    }

    /// Lint's tuning used to live in the one "extra arguments" string, which every install has a
    /// copy of. It now comes from the model's runtime profile, so a stored copy of an old built-in
    /// default is cleared and a string the user typed is left alone.
    private static func migrateToManagedTuning(_ defaults: UserDefaults) {
        let migrated = LocalServerArgumentsMigration.migrate(stored: defaults.string(forKey: Keys.localServerExtraArgs))
        defaults.set(migrated, forKey: Keys.localServerExtraArgs)
    }

    /// Tone used to be three modes of its own. What was stored as one becomes proofreading in that tone,
    /// and the prompt overrides follow (see `WritingSettingsMigration`). A tone that is already set is
    /// not overwritten.
    private static func migrateToWritingTone(_ defaults: UserDefaults) {
        if let stored = defaults.string(forKey: Keys.lastMode) {
            let migrated = WritingSettingsMigration.migrateLastMode(stored)
            defaults.set(migrated.mode.rawValue, forKey: Keys.lastMode)
            if let tone = migrated.proofreadTone, defaults.string(forKey: Keys.proofreadTone) == nil {
                defaults.set(tone.rawValue, forKey: Keys.proofreadTone)
            }
        }
        if let overrides = defaults.dictionary(forKey: Keys.systemPromptOverrides) as? [String: String] {
            defaults.set(WritingSettingsMigration.migrateOverrides(overrides), forKey: Keys.systemPromptOverrides)
        }
    }

    func tone(for mode: WritingMode) -> WritingTone {
        tones.tone(for: mode)
    }

    func setTone(_ tone: WritingTone, for mode: WritingMode) {
        tones.set(tone, for: mode)
    }

    func resolvedPrompt(for mode: WritingMode, tone: WritingTone, provider: ProviderKind) -> ResolvedWritingPrompt {
        // Register an Observation dependency: the store itself persists independently of SwiftUI.
        _ = promptRevision
        return sourcePrompts.resolve(
            provider: provider, mode: mode, tone: tone, customPrompt: customPrompt,
            translationLanguage: translationLanguage
        )
    }

    func isSystemPromptOverridden(for mode: WritingMode, tone: WritingTone, provider: ProviderKind) -> Bool {
        resolvedPrompt(for: mode, tone: tone, provider: provider).isOverride
    }

    func setSystemPromptOverride(_ text: String, for mode: WritingMode, tone: WritingTone, provider: ProviderKind) {
        let builtIn = WritingPromptComposer.compose(
            mode: mode, tone: tone, customPrompt: customPrompt, profile: .for(provider: provider),
            translationLanguage: translationLanguage
        )
        if sourcePrompts.set(text == builtIn ? nil : text, provider: provider, mode: mode, tone: tone) {
            promptsChanged()
        }
    }

    func resetSystemPromptOverride(for mode: WritingMode, tone: WritingTone, provider: ProviderKind) {
        if sourcePrompts.set(nil, provider: provider, mode: mode, tone: tone) { promptsChanged() }
    }

    private func promptsChanged() {
        promptRevision &+= 1
        onPromptsChanged?()
    }

    var memoryConfig: MemoryConfig {
        MemoryConfig(enabled: memoryEnabled, observation: memoryEnabled && observationEnabled)
    }

    /// Lint launches and talks to its own llama-server for a request that goes to the local llama.cpp
    /// provider (chosen, or picked by Automatic because Apple Intelligence is unavailable).
    func wantsManagedLocalServer(for route: WritingEngineRoute) -> Bool {
        route == .provider(.localLlama) && localServerAutoStart
    }

    /// The local server's settings as plain values. The `-hf` spec is the `.localLlama` provider's model field.
    var localAIConfiguration: LocalAIConfiguration {
        LocalAIConfiguration(
            runtimeSource: localRuntimeSource,
            customBinaryPath: localServerBinaryPath,
            modelSource: localModelSource,
            managedModel: ModelCatalog.descriptor(id: localManagedModelID) ?? ModelCatalog.recommended,
            huggingFaceSpec: localHFModel,
            port: localServerPort,
            idleSleepSeconds: localServerIdleSleep.seconds,
            extraArguments: localServerExtraArgs,
            autoStart: localServerAutoStart
        )
    }

    func runtimeConfig(for kind: ProviderKind) throws -> LLMRuntimeConfig {
        switch kind {
        case .appleIntelligence:
            return LLMRuntimeConfig(kind: kind, model: kind.defaultModel)
        case .localLlama:
            guard (1...65535).contains(localServerPort) else { throw LLMError.invalidURL }
            let model = localModelSource == .managed ? localManagedModelID : localAIConfiguration.effectiveHuggingFaceSpec
            return LLMRuntimeConfig(kind: kind, model: model, localPort: localServerPort)
        case .automatic:
            throw LLMError.unresolvedProvider
        }
    }
}

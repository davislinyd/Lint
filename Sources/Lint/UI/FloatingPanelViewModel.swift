import AppKit
import Foundation
import LintCore
import Observation

@MainActor
@Observable
final class FloatingPanelViewModel {
    var originalText = ""
    var resultText = ""
    /// Gloss of `resultText` in `translationLanguage` (bubble helper).
    var translationText = ""
    /// The language `translationText` is in.
    private(set) var translationLanguage: TranslationLanguage = .traditionalChinese
    var isTranslating = false { didSet { reportInteractiveActivity() } }
    var isStreaming = false { didSet { reportInteractiveActivity() } }
    var errorMessage: String? {
        didSet { if errorMessage == nil { setupErrorPending = false } }
    }
    /// The last local-server check failed because Local AI is not set up yet (a background warm-up
    /// can hit this without any message being shown).
    private var setupErrorPending = false
    /// The message on screen is "Local AI is not set up yet": the panel offers a Set Up Local AI
    /// button instead of leaving the user with a bare message.
    var needsLocalAISetup: Bool { setupErrorPending && errorMessage != nil }
    var onOpenLocalAISetup: (() -> Void)?
    var onOpenModelSettings: (() -> Void)?
    var statusNote: String?
    /// Compared against `statusNote` to clear it once the user types; keep one localized copy.
    static let noSelectionNote = String(localized: "沒有選取文字。可直接在左側輸入，再按「產生」。")
    var usedClipboardFallback = false
    /// The task. Choosing another one brings back the tone that task remembers.
    var mode: WritingMode = .proofread {
        didSet { if mode != oldValue { load(settings.tone(for: mode)) } }
    }
    /// How it should sound; each task remembers its own (see `SettingsStore.tones`). A tone the user
    /// picks is remembered, and takes the place of the one learned for the app the text is from; a
    /// tone that is only loaded for a suggestion (`load`) is neither.
    var tone: WritingTone = .preserve {
        didSet {
            guard tone != oldValue, !isLoadingTone else { return }
            settings.setTone(tone, for: mode)
            onToneChosen?(capture.lastCapture?.sourceBundleID)
        }
    }
    private var isLoadingTone = false
    /// The tone the user uses most in an app, by bundle ID, where observation mode learned one.
    var learnedTone: ((String?) -> WritingTone?)?
    /// The user picked a tone by hand, for text from this app.
    var onToneChosen: ((String?) -> Void)?
    /// The task, and the tone if one applies and was chosen: what the panel and the bubble call it.
    var modeTitle: String { mode.displayTitle(tone: tone) }
    var testOutput: String = ""
    var lastUsage: TokenUsage?
    /// Compact bubble session — use lowest latency settings.
    private(set) var isAutoSuggestSession = false

    let settings: SettingsStore
    private let capture: TextCaptureService
    private let llm: LLMService
    private let memory: MemoryCoordinator
    private let observer: FieldObserver
    private let localAI: LocalAISetupCoordinator
    private let appleIntelligence: any AppleIntelligenceAvailabilityChecking
    /// Only the newest request may put its answer on screen (see `WritingRequestTickets`).
    private var tickets = WritingRequestTickets()
    private var translationTask: Task<Void, Never>?
    /// The text `translationText` is a gloss of, once that gloss is complete.
    private var glossSource: String?
    private var streamTask: Task<Void, Never>?
    private var warmupTask: Task<Void, Never>?
    private var providerGeneration: UInt64 = 0
    /// What the panel last asked the model for, from its own text. Live output sends a request only
    /// when the panel asks for something else now.
    private var liveRequested: WritingRequestKey?
    private var liveTask: Task<Void, Never>?
    /// Set by the controller: live output stays quiet while the ⌥⌘L panel is not on screen.
    var isPanelVisible: () -> Bool = { false }
    /// Bumped each time the ⌥⌘L panel is shown: the view puts the caret in the original then.
    private(set) var originalFocusRequest = 0

    func requestOriginalFocus() {
        originalFocusRequest += 1
    }

    /// A finished suggestion, kept apart from `resultText` (which the user may edit) so feedback can
    /// compare the two. nil while streaming or after a failure, so half-streamed text never counts.
    private struct GeneratedSuggestion {
        let source: String
        let text: String
        let mode: WritingMode
        let tone: WritingTone
        /// Memories that were in the prompt that produced it.
        let usedMemoryIDs: [UUID]
        /// The engine that wrote it (Automatic resolved), as recorded with feedback.
        let provider: ProviderKind
        let model: String
        /// What a translation was written in; nil for the other tasks.
        let translationLanguage: TranslationLanguage?
    }
    private var generated: GeneratedSuggestion? {
        didSet { generatedIsObserved = generated.map(observeOpened) ?? false }
    }
    /// Observation mode follows the suggestion on screen, so what is done with it is reported.
    private var generatedIsObserved = false

    // Background prefetch while the selection chip is visible.
    private var prefetchTask: Task<Void, Never>?
    /// What the prefetch in flight (or finished) was asked for. It is used only for a request with an
    /// equal key: not one for another text, mode, tone, translation target or custom prompt.
    private var prefetchKey: WritingRequestKey?
    private var prefetchBuffer = ""
    private var prefetchUsedMemoryIDs: [UUID] = []
    private var prefetchFinished = false
    private var prefetchError: String?
    /// The engine the prefetch went to, and for the on-device path what the output check made of it.
    private var prefetchProvider: ProviderKind = .localLlama
    private var prefetchModel = ""
    private var prefetchNote: String?
    private var prefetchIsSuggestion = true
    private var prefetchAttachedToUI = false
    /// Observation mode was told that this prefetch is waiting behind the ready chip.
    private var prefetchReadyReported = false
    /// Gloss of the finished prefetch, fetched in the background so the bubble opens complete.
    private var prefetchTranslationTask: Task<Void, Never>?
    private var prefetchTranslation: (language: TranslationLanguage, text: String)?
    private(set) var isPrefetching = false { didSet { reportInteractiveActivity() } }
    private(set) var isPrefetchReady = false
    /// Called when prefetch state flips (chip label can refresh).
    var onPrefetchStateChange: (() -> Void)?

    init(
        settings: SettingsStore, capture: TextCaptureService, llm: LLMService, memory: MemoryCoordinator,
        localAI: LocalAISetupCoordinator,
        appleIntelligence: any AppleIntelligenceAvailabilityChecking = SystemAppleIntelligence()
    ) {
        self.settings = settings
        self.capture = capture
        self.llm = llm
        self.memory = memory
        self.observer = FieldObserver(settings: settings, memory: memory)
        self.localAI = localAI
        self.appleIntelligence = appleIntelligence
        loadSelectionFromSettings()
    }

    /// The task last used and its tone: the tone that task remembers or, for an automatic suggestion
    /// for text from `app`, the one learned for that app.
    private func loadSelectionFromSettings(app: String? = nil) {
        mode = settings.lastMode
        load(requestTone(for: mode, app: app))
    }

    /// Sets the tone without it counting as the user's choice.
    private func load(_ tone: WritingTone) {
        isLoadingTone = true
        self.tone = tone
        isLoadingTone = false
    }

    /// The tone an automatic suggestion for text from `app` is asked for: the one the user uses there
    /// most of the time, where observation mode learned one (proofreading only), else the tone
    /// chosen for the task. The chosen tone itself, and the menu that shows it, stay as they are.
    private func requestTone(for mode: WritingMode, app: String?) -> WritingTone {
        if mode == .proofread, let learned = learnedTone?(app) { return learned }
        return settings.tone(for: mode)
    }

    func adoptCapture(_ result: TextCaptureService.CaptureResult) {
        capture.adopt(result)
        // Whether Replace will have an AX target.
        DiagnosticLog.shared.log("capture", "adopt \(result.diagnosticTarget) chars=\(result.text.count)")
    }

    /// Start (or keep) a background suggestion for the current selection chip.
    func beginPrefetch(for result: TextCaptureService.CaptureResult) {
        let key = currentRequestKey(for: result.text, app: result.sourceBundleID)
        if prefetchKey == key, (isPrefetching || isPrefetchReady || prefetchAttachedToUI) {
            return
        }
        cancelPrefetch()
        prefetchKey = key
        prefetchBuffer = ""
        prefetchFinished = false
        prefetchError = nil
        prefetchAttachedToUI = false
        isPrefetching = true
        isPrefetchReady = false
        onPrefetchStateChange?()
        prefetchNote = nil
        prefetchIsSuggestion = true
        let adopted = result
        // Built now, not when the request goes out: it has to be the prompt that `key` stands for.
        let prompts = Dictionary(uniqueKeysWithValues: ProviderKind.allCases.filter { $0 != .automatic }.map {
            ($0.rawValue, settings.resolvedPrompt(for: key.mode, tone: key.tone, provider: $0))
        })
        prefetchTask = Task { [weak self] in
            await self?.runPrefetch(for: adopted, key: key, prompts: prompts)
        }
    }

    /// The request the settings in force now make for `source`, text from `app`.
    private func currentRequestKey(for source: String, app: String?) -> WritingRequestKey {
        let mode = settings.lastMode
        return WritingRequestKey(
            source: source, mode: mode,
            tone: requestTone(for: mode, app: app).effective(for: source, mode: mode, mixed: settings.mixedTextHandling),
            customPrompt: settings.customPrompt,
            translationLanguage: settings.translationLanguage, promptRevision: settings.promptRevision
        )
    }

    /// Proofreading wants near-deterministic output, but llama-server samples at about 0.8 unless
    /// told otherwise.
    private static func rewriteTemperature(for kind: ProviderKind) -> Double? {
        kind == .localLlama ? 0.3 : nil
    }

    private var lastModelActivity = Date.distantPast

    /// The local model can be paged out while idle, making the next request take seconds
    /// (seen 4–13 s). Touch it (same system prompt as prefetch, so its KV prefix is cached
    /// too) as soon as typing starts, so the load overlaps with typing instead of the check.
    /// Only for Lint's local server. Apple Intelligence is not warmed up: `LanguageModelSession.prewarm`
    /// made no measurable difference on the development Mac (docs/APPLE-INTELLIGENCE.md), so the model
    /// is touched only by a real request.
    func warmUpIfIdle() {
        guard Date().timeIntervalSince(lastModelActivity) > 60 else { return }
        lastModelActivity = Date()
        warmupTask?.cancel()
        warmupTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let mode = self.settings.lastMode
            let tone = self.requestTone(for: mode, app: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
            let route = await self.resolveRoute(mode: mode, tone: tone)
            guard self.settings.wantsManagedLocalServer(for: route) else { return }
            do {
                try await self.ensureLocalServerIfNeeded(for: route)
                let config = try self.settings.runtimeConfig(for: .localLlama)
                let request = ChatRequest(
                    model: config.model,
                    // The prompt the next request will start with, so llama-server caches its prefix.
                    systemPrompt: self.settings.resolvedPrompt(for: mode, tone: tone, provider: .localLlama).text,
                    userText: "hi",
                    maxTokens: 1,
                    reasoningEffort: .low
                )
                for try await _ in try self.llm.stream(config: config, request: request) {}
            } catch {}
        }
    }

    func cancelPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchTranslationTask?.cancel()
        prefetchTranslationTask = nil
        prefetchTranslation = nil
        isPrefetching = false
        isPrefetchReady = false
        prefetchKey = nil
        prefetchBuffer = ""
        prefetchUsedMemoryIDs = []
        prefetchFinished = false
        prefetchError = nil
        prefetchNote = nil
        prefetchIsSuggestion = true
        prefetchAttachedToUI = false
        prefetchReadyReported = false
        onPrefetchStateChange?()
    }

    /// The chip over `result` says a suggestion is ready: one the user can see is there and has not
    /// looked at. Observation mode is told once per prefetch, and only of plain proofreading.
    func readyChipShown(for result: TextCaptureService.CaptureResult) {
        guard isPrefetchReady, !prefetchReadyReported, prefetchIsSuggestion,
              let key = prefetchKey, key.mode == .proofread, key.source == result.text
        else { return }
        prefetchReadyReported = true
        observer.suggestionReady(
            ObservedSuggestion(
                original: key.source, suggestion: prefetchBuffer, tone: key.tone,
                provider: prefetchProvider.rawValue, model: prefetchModel, usedMemoryIDs: prefetchUsedMemoryIDs
            ),
            for: result
        )
    }

    /// Tells observation mode that a finished suggestion is on screen. Only proofreading is
    /// followed, and only a suggestion for the text Lint captured in a field: not one for text
    /// typed into the panel. Returns whether it is followed.
    private func observeOpened(_ generated: GeneratedSuggestion) -> Bool {
        guard generated.mode == .proofread, let captured = capture.lastCapture, captured.text == generated.source
        else { return false }
        return observer.opened(
            ObservedSuggestion(
                original: generated.source, suggestion: generated.text, tone: generated.tone,
                provider: generated.provider.rawValue, model: generated.model, usedMemoryIDs: generated.usedMemoryIDs
            ),
            for: captured
        )
    }

    /// Chip click: reuse prefetch if it matches, otherwise stream fresh.
    func consumePrefetchOrStream(_ result: TextCaptureService.CaptureResult) {
        let text = result.text
        // Only a prefetch made for what the settings ask for now; after a change of mode, tone or
        // translation target (from the status menu, say) it would answer another question.
        if prefetchKey == currentRequestKey(for: text, app: result.sourceBundleID) {
            errorMessage = nil
            statusNote = nil
            generated = nil
            isAutoSuggestSession = true
            loadSelectionFromSettings(app: result.sourceBundleID)
            originalText = text
            usedClipboardFallback = result.usedClipboardFallback
            lastUsage = nil
            resultText = prefetchBuffer
            if prefetchFinished {
                isStreaming = false
                errorMessage = prefetchError
                statusNote = prefetchNote
                prefetchTask = nil
                isPrefetching = false
                onPrefetchStateChange?()
                if prefetchError == nil, !resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    generated = prefetchIsSuggestion ? GeneratedSuggestion(
                        source: text, text: resultText, mode: mode, tone: tone, usedMemoryIDs: prefetchUsedMemoryIDs,
                        provider: prefetchProvider, model: prefetchModel, translationLanguage: prefetchKey?.translationLanguage
                    ) : nil
                    if let gloss = prefetchTranslation, gloss.language == settings.translationLanguage {
                        cancelTranslation()
                        translationLanguage = gloss.language
                        translationText = gloss.text
                        glossSource = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else {
                        prefetchTranslationTask?.cancel()
                        scheduleTranslationOfResult()
                    }
                } else {
                    // No suggestion to gloss: what is on screen glosses an earlier one.
                    clearTranslation()
                }
                return
            }
            // Still running — attach the live buffer to the bubble UI. The gloss on screen is of an
            // earlier suggestion; this one gets its own when it is done.
            clearTranslation()
            prefetchAttachedToUI = true
            isStreaming = true
            onPrefetchStateChange?()
            return
        }
        cancelPrefetch()
        prepareAutoSuggestUI(with: result)
        streamAdoptedCapture(result)
    }

    /// `showPanel` runs once the selection has been read: showing the panel activates Lint, and from then on
    /// the focused element is Lint's own, not the field the selection is in.
    func captureAndStream(showPanel: @escaping @MainActor () -> Void) {
        streamTask?.cancel()
        streamTask = Task { await runCaptureAndStream(showPanel: showPanel) }
    }

    /// Auto-suggest path: capture already adopted on TextCaptureService.
    func prepareAutoSuggestUI(with result: TextCaptureService.CaptureResult) {
        errorMessage = nil
        resultText = ""
        generated = nil
        clearTranslation()
        statusNote = nil
        isAutoSuggestSession = true
        loadSelectionFromSettings(app: result.sourceBundleID)
        originalText = result.text
        usedClipboardFallback = result.usedClipboardFallback
        isStreaming = true
        lastUsage = nil
    }

    func streamAdoptedCapture(_ result: TextCaptureService.CaptureResult) {
        streamTask?.cancel()
        streamTask = Task { await runAdoptedCapture(result) }
    }

    /// Show bubble chrome with a status/error and no streaming.
    func prepareMessageOnly(_ message: String) {
        streamTask?.cancel()
        cancelPrefetch()
        clearTranslation()
        isStreaming = false
        isAutoSuggestSession = true
        originalText = ""
        resultText = ""
        generated = nil
        lastUsage = nil
        errorMessage = message
        statusNote = nil
    }

    /// Run it again. When the preserve tone answered with the text as it is, the same request would
    /// only say so again: the retry is in the idiomatic tone instead (`UnchangedAdvice.tryIdiomatic`).
    func retry() {
        if unchangedAdvice == .tryIdiomatic {
            tone = .idiomatic
        }
        generateFromOriginal()
    }

    /// Set while a finished suggestion on screen is the text itself; nil once the text or the result
    /// is edited, and when the guard kept the source (its own note says why).
    var unchangedAdvice: UnchangedAdvice? {
        guard !isStreaming, errorMessage == nil, let generated,
              generated.source == originalText, generated.text == resultText
        else { return nil }
        return UnchangedAdvice.advice(source: generated.source, answer: generated.text, mode: generated.mode, tone: generated.tone)
    }

    /// A finished suggestion is on screen, so the bubble can open it for editing.
    var canEditResult: Bool {
        !isStreaming && !resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Run the model on whatever is currently in `originalText` (selection or typed).
    func generateFromOriginal() {
        // Running again on the same text, mode and tone is a rejection; a new text, mode or tone is not.
        // The suggestion records the tone it was written in, which for Chinese text is not the menu tone.
        if let generated, generated.source == originalText, generated.mode == mode, generated.tone.menuTone == tone {
            recordFeedback(.regenerated)
        }
        startStream(forceLowReasoning: isAutoSuggestSession)
    }

    private func startStream(forceLowReasoning: Bool, live: Bool = false) {
        streamTask?.cancel()
        cancelPrefetch()
        errorMessage = nil
        if statusNote == Self.noSelectionNote {
            statusNote = nil
        }
        streamTask = Task { await runStream(forceLowReasoning: forceLowReasoning, live: live) }
    }

    /// Live output is switched on and the engine costs nothing per request.
    var liveOutputIsOn: Bool {
        LivePanelOutput.isOn(enabled: settings.livePanelOutput, provider: settings.providerKind)
    }

    /// Whether the panel can offer the switch at all.
    var liveOutputIsAvailable: Bool {
        LivePanelOutput.isAvailable(for: settings.providerKind)
    }

    /// The request the panel's text and settings make now.
    private var panelRequestKey: WritingRequestKey {
        WritingRequestKey(
            source: originalText.trimmingCharacters(in: .whitespacesAndNewlines), mode: mode,
            tone: writingTone(for: originalText), customPrompt: settings.customPrompt,
            translationLanguage: settings.translationLanguage, promptRevision: settings.promptRevision
        )
    }

    private var shouldGenerateLive: Bool {
        isPanelVisible() && LivePanelOutput.shouldGenerate(
            enabled: settings.livePanelOutput, provider: settings.providerKind,
            requested: liveRequested, current: panelRequestKey
        )
    }

    /// Live output: called when the panel's text, task, tone or translation language changes. The
    /// request goes out once typing pauses; one still running for older text is cancelled then.
    func scheduleLiveGeneration() {
        liveTask?.cancel()
        liveTask = nil
        guard shouldGenerateLive else { return }
        liveTask = Task { [weak self] in
            do { try await Task.sleep(for: LivePanelOutput.pause) } catch { return }
            self?.generateLive()
        }
    }

    /// Unlike `generateFromOriginal`, this is not a rejection of the answer on screen, so it records no
    /// feedback; the answer stays until the new one starts, instead of the pane going blank at each pause.
    private func generateLive() {
        guard shouldGenerateLive else { return }
        startStream(forceLowReasoning: true, live: true)
    }

    func cancelStream() {
        streamTask?.cancel()
        streamTask = nil
        tickets.invalidate()
        if prefetchAttachedToUI {
            cancelPrefetch()
        }
        isStreaming = false
    }

    func cancelForProviderChange() {
        providerGeneration &+= 1
        if isStreaming {
            if generated == nil { resultText = "" }
            testOutput = ""
        }
        cancelStream()
        cancelPrefetch()
        liveTask?.cancel()
        liveTask = nil
        liveRequested = nil
        warmupTask?.cancel()
        warmupTask = nil
        if isTranslating { clearTranslation() } else { cancelTranslation() }
        errorMessage = nil
    }

    func copyResult() {
        guard !resultText.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(resultText, forType: .string)
        recordFeedback(.copied)
        if generatedIsObserved { observer.copied() }
    }

    @discardableResult
    func replaceOriginalReturningError() async -> String? {
        if let message = await capture.replaceLast(with: resultText) {
            errorMessage = message
            return message
        }
        recordFeedback(.replaced)
        if generatedIsObserved { observer.replaced(written: resultText) }
        return nil
    }

    /// Says whether the user is waiting on a suggestion, so that the upkeep of the remembered memories
    /// keeps out of the way of it.
    private func reportInteractiveActivity() {
        memory.setInteractiveActivity(isStreaming || isPrefetching || isTranslating)
    }

    /// Lint edits English only: a proofread of text without any English, or in another language
    /// written in Latin letters, is not sent to a model, so the local one is not even woken for it. Text
    /// in another script that mixes in English has its English edited, as Chinese does. The native tone
    /// is the exception: it writes English from a text in any language.
    private static func hasNoEnglish(_ text: String, mode: WritingMode, tone: WritingTone) -> Bool {
        mode == .proofread && !tone.isNative && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!TextScript.hasEnglish(text) || TextScript.isOtherLanguage(text) && !TextScript.writesInAnotherScript(text))
    }

    private static var noEnglishMessage: String { String(localized: "Lint 只校對英文，這段文字裡沒有英文。") }

    /// The prompt with the user's remembered habits added; untouched, and without a moment's delay,
    /// while memory is off. The lookup runs off the main actor and is cut short rather than let
    /// it hold a suggestion back.
    private func personalize(
        _ prompt: String, for text: String, mode: WritingMode, tone: WritingTone, english: Bool,
        translationLanguage: TranslationLanguage?
    ) async -> PersonalizedPrompt {
        guard settings.memoryEnabled else {
            return PersonalizedPrompt(systemPrompt: prompt, usedMemoryIDs: [])
        }
        return await memory.personalize(
            prompt: prompt, for: text, mode: mode, tone: tone, english: english,
            translationLanguage: translationLanguage ?? .traditionalChinese, config: settings.memoryConfig
        )
    }

    /// Tells memory what the user did with the suggestion on screen. Fire and
    /// forget; a suggestion that never finished streaming is passed as nil and ignored there.
    private func recordFeedback(_ gesture: UserGesture) {
        guard settings.memoryEnabled else { return }
        // A translation into another language is only there to be read: nothing is remembered from it.
        if let language = generated?.translationLanguage, language != .traditionalChinese { return }
        let feedback = MemoryFeedback(
            gesture: gesture,
            mode: generated?.mode ?? mode,
            tone: generated?.tone ?? tone,
            originalText: generated?.source ?? originalText,
            generatedText: generated?.text,
            finalText: resultText,
            provider: (generated?.provider ?? settings.providerKind).rawValue,
            model: generated?.model ?? "",
            usedMemoryIDs: generated?.usedMemoryIDs ?? []
        )
        let config = settings.memoryConfig
        Task { [memory] in
            await memory.recordFeedback(feedback, config: config)
        }
    }

    func testConnection() {
        streamTask?.cancel()
        streamTask = Task { await runTestConnection() }
    }

    /// Where a request goes now (see `WritingEngineRouter`). Cheap: Apple Intelligence's status is a
    /// property read, and local AI is only looked at (never started) if it has not been yet.
    private func resolveRoute(mode: WritingMode?, tone: WritingTone?) async -> WritingEngineRoute {
        let selected = settings.providerKind
        let apple = selected == .automatic || selected == .appleIntelligence
            ? appleIntelligence.currentStatus() : .unavailable
        // Under Automatic, a native rewrite asks whether the local AI is ready even when Apple
        // Intelligence is (`WritingEngineRouter.route`).
        let needsLocalCheck = selected == .automatic
            && (!apple.isAvailable || WritingEngineRouter.prefersLocalModel(mode: mode, tone: tone))
        if needsLocalCheck, !localAI.hasChecked {
            await localAI.refresh()
        }
        return WritingEngineRouter.route(
            selected: selected, apple: apple,
            localAIReady: localAI.hasChecked && localAI.runtimeReady && localAI.modelReady,
            mode: mode, tone: tone
        )
    }

    /// The engine for a request, ready to use: Lint's local server is started only when the request
    /// goes to it. When nothing can take the request, a friendly error (with the local AI setup
    /// button only where `WritingEngineRouter.offersLocalAISetup` says so).
    private func prepareEngine(mode: WritingMode? = nil, tone: WritingTone? = nil) async throws -> WritingEngineRoute {
        let generation = providerGeneration
        do {
            try checkProviderGeneration(generation)
            let route = await resolveRoute(mode: mode, tone: tone)
            try checkProviderGeneration(generation)
            if case .unavailable(let status) = route {
                if WritingEngineRouter.offersLocalAISetup(selected: settings.providerKind, apple: status, localAIReady: false) {
                    setupErrorPending = true
                }
                throw AppleIntelligenceError.unavailable(status)
            }
            if route == .appleIntelligence {
                localAI.releaseForAppleIntelligence()
            }
            try await ensureLocalServerIfNeeded(for: route)
            try checkProviderGeneration(generation)
            return route
        } catch {
            try checkProviderGeneration(generation)
            throw error
        }
    }

    private func checkProviderGeneration(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard generation == providerGeneration else { throw CancellationError() }
    }

    private func ensureLocalServerIfNeeded(for route: WritingEngineRoute) async throws {
        guard route == .provider(.localLlama) else { return }
        do {
            try await localAI.ensureServerRunning()
        } catch let error as LocalAIError where error.needsSetup {
            // Not set up yet: a friendly message with a way forward, never a connection error.
            setupErrorPending = true
            throw error
        }
    }

    func openLocalAISetup() {
        onOpenLocalAISetup?()
    }

    func openModelSettings() {
        onOpenModelSettings?()
    }

    private func runPrefetch(
        for result: TextCaptureService.CaptureResult, key: WritingRequestKey,
        prompts: [String: ResolvedWritingPrompt]
    ) async {
        guard !Task.isCancelled, prefetchKey == key, key.promptRevision == settings.promptRevision else { return }
        if Self.hasNoEnglish(result.text, mode: key.mode, tone: key.tone) {
            prefetchFinished = true
            isPrefetching = false
            isPrefetchReady = false
            prefetchError = Self.noEnglishMessage
            onPrefetchStateChange?()
            return
        }
        let route: WritingEngineRoute
        do {
            route = try await prepareEngine(mode: key.mode, tone: key.tone)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, prefetchKey == key, key.promptRevision == settings.promptRevision else { return }
            DiagnosticLog.shared.log("write", "no engine \(DiagnosticLog.describe(error))")
            prefetchError = error.localizedDescription
            prefetchFinished = true
            isPrefetching = false
            isPrefetchReady = false
            if prefetchAttachedToUI {
                errorMessage = prefetchError
                isStreaming = false
            }
            onPrefetchStateChange?()
            return
        }
        let source = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled, prefetchKey == key, key.promptRevision == settings.promptRevision else { return }
        guard !source.isEmpty else {
            prefetchFinished = true
            isPrefetching = false
            isPrefetchReady = false
            prefetchError = String(localized: "沒有原文可送出。")
            onPrefetchStateChange?()
            return
        }

        let started = ContinuousClock.now
        var outcome = "streamed"
        do {
            guard let kind = route.providerKind else { return }
            let config = try settings.runtimeConfig(for: kind)
            Self.logWriteStart(config, mode: key.mode, tone: key.tone, characters: source.count, background: true)
            prefetchProvider = kind
            prefetchModel = config.model
            let onDevice = route == .appleIntelligence
            guard let resolved = prompts[kind.rawValue] else { return }
            let profile = resolved.profile
            let basePrompt = resolved.baseText(terse: true)
            let personalized = await personalize(
                basePrompt, for: result.text, mode: key.mode, tone: key.tone, english: profile.isEnglish,
                translationLanguage: key.translationLanguage
            )
            // More typing cancels this prefetch; do not send the model a request for stale text.
            if Task.isCancelled { return }
            prefetchUsedMemoryIDs = personalized.usedMemoryIDs
            if onDevice || Self.guardsLocally(mode: key.mode, tone: key.tone, prompt: resolved, source: result.text) {
                let written = try await writeGuarded(
                    onDevice: onDevice, config: config, systemPrompt: personalized.systemPrompt, source: result.text,
                    mode: key.mode, tone: key.tone, reasoningEffort: .low
                ) { [weak self] usage in
                    if self?.prefetchAttachedToUI == true { self?.lastUsage = usage }
                }
                // A newer selection replaced this prefetch while the model was answering.
                if Task.isCancelled || prefetchKey != key { return }
                prefetchBuffer = written.text
                outcome = written.outcome.diagnosticName
                prefetchNote = Self.note(for: written.outcome)
                prefetchIsSuggestion = Self.isSuggestion(written.outcome)
            } else {
                let request = ChatRequest(
                    model: config.model,
                    systemPrompt: resolved.needsLanguageHint
                        ? WritingPromptComposer.withLanguageLine(personalized.systemPrompt, for: result.text, mode: key.mode, tone: key.tone)
                        : personalized.systemPrompt,
                    userText: result.text,
                    reasoningEffort: .low,
                    temperature: Self.rewriteTemperature(for: config.kind)
                )
                let stream = try llm.stream(config: config, request: request)
                for try await event in stream {
                    if Task.isCancelled { break }
                    switch event {
                    case .text(let token):
                        prefetchBuffer.append(token)
                        if prefetchAttachedToUI {
                            resultText = prefetchBuffer
                        }
                    case .usage(let usage):
                        if prefetchAttachedToUI {
                            lastUsage = usage
                        }
                    }
                }
            }
            if Task.isCancelled || prefetchKey != key || key.promptRevision != settings.promptRevision { return }
            Self.logWriteDone(characters: prefetchBuffer.count, outcome: outcome, since: started)
            prefetchFinished = true
            lastModelActivity = Date()
            isPrefetching = false
            isPrefetchReady = prefetchError == nil && !prefetchBuffer.isEmpty
            if prefetchAttachedToUI {
                resultText = prefetchBuffer
                isStreaming = false
                errorMessage = prefetchBuffer.isEmpty ? (prefetchError ?? String(localized: "沒有收到建議。")) : nil
                statusNote = prefetchNote
                if errorMessage == nil {
                    generated = prefetchIsSuggestion ? GeneratedSuggestion(
                        source: result.text, text: prefetchBuffer, mode: key.mode, tone: key.tone,
                        usedMemoryIDs: personalized.usedMemoryIDs, provider: kind, model: config.model,
                        translationLanguage: key.translationLanguage
                    ) : nil
                    scheduleTranslationOfResult()
                }
            } else if isPrefetchReady {
                startPrefetchTranslation(route: route)
            }
            onPrefetchStateChange?()
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled || prefetchKey != key || key.promptRevision != settings.promptRevision { return }
            DiagnosticLog.shared.log("write", "failed \(DiagnosticLog.describe(error))")
            prefetchError = error.localizedDescription
            // What streamed in before the error is a cut-off answer, not a suggestion.
            prefetchBuffer = ""
            prefetchFinished = true
            isPrefetching = false
            isPrefetchReady = false
            if prefetchAttachedToUI {
                isStreaming = false
                resultText = ""
                errorMessage = error.localizedDescription
            }
            onPrefetchStateChange?()
        }
    }

    /// Lint's own model takes the guarded path only where `WritingGuardPolicy.guardsLocalModel` says
    /// so; with the English prompts only, which are the ones the guard was measured with.
    private static func guardsLocally(mode: WritingMode, tone: WritingTone, prompt: ResolvedWritingPrompt, source: String) -> Bool {
        prompt.profile == .english(.localModel) && WritingGuardPolicy.guardsLocalModel(
            mode: mode, tone: tone, source: prompt.isOverride ? "" : source
        )
    }

    /// The guarded path: every answer is checked, a failed one is retried once, and a proofread that
    /// still fails keeps the source (`WritingPipeline`); each answer arrives whole. On device the text
    /// is also split if it is too long for the model's context. Lint's own model gets the request the
    /// unguarded path would send it, with the answer's length capped.
    private func writeGuarded(
        onDevice: Bool, config: LLMRuntimeConfig, systemPrompt: String, source: String, mode: WritingMode, tone: WritingTone,
        reasoningEffort: ReasoningEffort, onUsage: (TokenUsage) -> Void
    ) async throws -> WritingPipelineResult {
        let budget = onDevice ? AppleFoundationModelProvider.contextSize.map {
            WritingChunkBudget(contextSize: $0, instructions: systemPrompt)
        } : nil
        return try await WritingPipeline.run(
            source: source, mode: mode, tone: tone, systemPrompt: systemPrompt, budget: budget
        ) { prompt, text in
            let request = onDevice
                ? ChatRequest(
                    model: config.model, systemPrompt: prompt, userText: text,
                    maxTokens: WritingPipeline.responseTokenLimit(for: text), reasoningEffort: nil,
                    transformsUserText: mode != .custom
                )
                : ChatRequest(
                    model: config.model, systemPrompt: prompt, userText: text,
                    maxTokens: WritingPipeline.responseTokenLimit(for: text), reasoningEffort: reasoningEffort,
                    temperature: Self.rewriteTemperature(for: config.kind)
                )
            var answer = ""
            for try await event in try llm.stream(config: config, request: request) {
                switch event {
                case .text(let token): answer += token
                case .usage(let usage): onUsage(usage)
                }
            }
            return answer
        }
    }

    /// A writing request in the diagnostic log: which engine and how long the text is, never the text.
    private static func logWriteStart(
        _ config: LLMRuntimeConfig, mode: WritingMode, tone: WritingTone, characters: Int, background: Bool
    ) {
        DiagnosticLog.shared.log(
            "write",
            "start mode=\(mode.rawValue) tone=\(tone.rawValue) engine=\(config.kind.rawValue) model=\(config.model) chars=\(characters) background=\(background)"
        )
    }

    private static func logWriteDone(characters: Int, outcome: String, since start: ContinuousClock.Instant) {
        let elapsed = (ContinuousClock.now - start).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        DiagnosticLog.shared.log("write", "done chars=\(characters) outcome=\(outcome) seconds=\(String(format: "%.1f", seconds))")
    }

    /// What to tell the user when the output check changed what they see.
    private static func note(for outcome: GuardedWritingResult.Outcome) -> String? {
        switch outcome {
        case .accepted, .acceptedAfterRetry: nil
        case .keptSource: String(localized: "模型的建議改動過多或漏掉了原文內容，所以保留原文。")
        case .flagged(let issues) where issues.allSatisfy(\.isVoiceOnly):
            String(localized: "這份結果的語氣可能和原文略有不同，使用前請先核對。")
        case .flagged: String(localized: "這份結果可能漏掉或改動了原文的部分內容，使用前請先核對。")
        }
    }

    /// The source text kept as a fallback is not something the model suggested, so it is not
    /// feedback on a suggestion either.
    private static func isSuggestion(_ outcome: GuardedWritingResult.Outcome) -> Bool {
        if case .keptSource = outcome { return false }
        return true
    }

    /// The tone a request in the panel's mode and tone is written in for `text` (`WritingTone.effective`).
    private func writingTone(for text: String) -> WritingTone {
        tone.effective(for: text, mode: mode, mixed: settings.mixedTextHandling)
    }

    private func runAdoptedCapture(_ result: TextCaptureService.CaptureResult) async {
        do {
            _ = try await prepareEngine(mode: mode, tone: writingTone(for: result.text))
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if !isAutoSuggestSession || originalText != result.text {
            prepareAutoSuggestUI(with: result)
        }
        await runStream(forceLowReasoning: true)
    }

    private func runCaptureAndStream(showPanel: @MainActor () -> Void) async {
        // Without a selection, the text being written in the field, as ⌥⌘K takes it.
        let captured = await capture.capture(allowSelectAll: true, focusedField: true)
        showPanel()
        do {
            _ = try await prepareEngine(mode: mode, tone: writingTone(for: captured?.text ?? ""))
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        errorMessage = nil
        resultText = ""
        generated = nil
        liveRequested = nil
        originalText = ""
        statusNote = nil
        isAutoSuggestSession = false
        loadSelectionFromSettings()
        usedClipboardFallback = false
        if let captured {
            originalText = captured.text
            usedClipboardFallback = captured.usedClipboardFallback
            if captured.usedClipboardFallback {
                if !AccessibilityPermission.isTrusted {
                    statusNote = String(localized: "未授權輔助功能，已改用剪貼簿擷取。")
                } else {
                    statusNote = String(localized: "此應用程式無法用輔助功能讀取選取，已改用剪貼簿。")
                }
            }
            await runStream()
            return
        }
        // No selection: keep panel open for manual input.
        statusNote = Self.noSelectionNote
    }

    
    private func cancelTranslation() {
        translationTask?.cancel()
        translationTask = nil
        isTranslating = false
    }

    private func clearTranslation() {
        cancelTranslation()
        translationText = ""
        glossSource = nil
    }

    /// After a suggestion is ready, fetch a short gloss in the translation language for the bubble.
    private func scheduleTranslationOfResult() {
        cancelTranslation()
        let source = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else {
            translationText = ""
            return
        }
        let language = settings.translationLanguage
        translationTask = Task { await self.translateResult(source, into: language) }
    }

    /// The bubble's editor changed the result, so the gloss follows it: once typing pauses
    /// (`whileTyping`), or at once when the edit ends. The gloss on screen stays until the new one is
    /// complete, and text that already has its gloss (typed and deleted again) asks for nothing.
    func translateEditedResult(whileTyping: Bool) {
        let source = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        cancelTranslation()
        guard source != glossSource else { return }
        guard !source.isEmpty else {
            translationText = ""
            glossSource = nil
            return
        }
        let language = settings.translationLanguage
        translationTask = Task {
            if whileTyping {
                // One request per pause, not one per key.
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            }
            await self.translateResult(source, into: language, keepingShown: true, freeEnginesOnly: whileTyping)
        }
    }

    /// The reading aid under a suggestion: the English translation prompt where the engine takes the
    /// English prompts, the original short one elsewhere.
    private static func glossPrompt(for kind: ProviderKind, into language: TranslationLanguage) -> String {
        let profile = WritingPromptProfile.for(provider: kind)
        return profile.isEnglish
            ? WritingPromptComposer.compose(
                mode: .translate, tone: .preserve, customPrompt: "", profile: profile, translationLanguage: language
            )
            : translationSystemPrompt(into: language)
    }

    private static func translationSystemPrompt(into language: TranslationLanguage) -> String {
        let name = language.chineseName
        return """
            你是翻譯。把使用者文字譯成流暢的\(language == .traditionalChinese ? "台灣繁體中文" : name)。
            只輸出譯文，不要引號、標籤或說明。
            若原文已是\(name)，原樣輸出即可。
            保留專有名詞、產品名、程式碼與 URL。
            """
    }

    /// Only prefetch the gloss with Lint’s local model, for a suggestion the user may never open.
    private func startPrefetchTranslation(route: WritingEngineRoute) {
        guard settings.wantsManagedLocalServer(for: route) else { return }
        let source = prefetchBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = settings.translationLanguage
        prefetchTranslationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let config = try self.settings.runtimeConfig(for: .localLlama)
                let request = ChatRequest(
                    model: config.model,
                    systemPrompt: Self.glossPrompt(for: .localLlama, into: language),
                    userText: source,
                    maxTokens: 512,
                    reasoningEffort: .low
                )
                var out = ""
                for try await event in try self.llm.stream(config: config, request: request) {
                    if case .text(let token) = event { out += token }
                }
                if !Task.isCancelled {
                    self.prefetchTranslation = (language, out.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            } catch {}
        }
    }

    /// `keepingShown`: the gloss on screen stays until the new one is complete, instead of being
    /// cleared and rewritten as it streams (no flicker, and no half gloss left by a cancel).
    private func translateResult(
        _ source: String, into language: TranslationLanguage, keepingShown: Bool = false, freeEnginesOnly: Bool = false
    ) async {
        guard !Task.isCancelled else { return }
        let generation = providerGeneration
        isTranslating = true
        translationLanguage = language
        if !keepingShown {
            translationText = ""
        }
        defer { if generation == providerGeneration { isTranslating = false } }
        do {
            let route = try await prepareEngine()
            guard !Task.isCancelled, generation == providerGeneration else { return }
            guard let kind = route.providerKind else { return }
            if freeEnginesOnly, kind != .localLlama, kind != .appleIntelligence {
                // The gloss on screen is of the text before this edit.
                translationText = ""
                glossSource = nil
                return
            }
            let config = try settings.runtimeConfig(for: kind)
            let onDevice = route == .appleIntelligence
            let request = ChatRequest(
                model: config.model,
                systemPrompt: Self.glossPrompt(for: kind, into: language),
                userText: source,
                maxTokens: 512,
                reasoningEffort: .low,
                transformsUserText: onDevice
            )
            let stream = try llm.stream(config: config, request: request)
            var out = ""
            for try await event in stream {
                if Task.isCancelled { return }
                if case .text(let token) = event {
                    out += token
                    if !keepingShown {
                        translationText = out
                    }
                }
            }
            if !Task.isCancelled {
                translationText = out.trimmingCharacters(in: .whitespacesAndNewlines)
                glossSource = source
            }
        } catch is CancellationError {
            return
        } catch {
            // Soft-fail: gloss is optional; keep the suggestion usable.
            if Task.isCancelled { return }
            if translationText.isEmpty {
                translationText = ""
            }
            // The gloss kept on screen is of the text before the edit.
            if keepingShown {
                translationText = ""
                glossSource = nil
            }
        }
    }

    /// `live` (the panel answering what is typed): the answer on screen stays until the new one starts
    /// to arrive, and no gloss is fetched, which only the bubble shows and which would keep the single
    /// model slot from the next request.
    private func runStream(forceLowReasoning: Bool = false, live: Bool = false) async {
        guard !Task.isCancelled else { return }
        let revision = settings.promptRevision
        // Set before anything is awaited, so a pause in typing meanwhile does not ask again.
        liveRequested = panelRequestKey
        if Self.hasNoEnglish(originalText, mode: mode, tone: writingTone(for: originalText)) {
            errorMessage = Self.noEnglishMessage
            isStreaming = false
            return
        }
        let route: WritingEngineRoute
        do {
            route = try await prepareEngine(mode: mode, tone: writingTone(for: originalText))
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, revision == settings.promptRevision else { return }
            DiagnosticLog.shared.log("write", "no engine \(DiagnosticLog.describe(error))")
            errorMessage = error.localizedDescription
            return
        }
        guard !Task.isCancelled, revision == settings.promptRevision else { return }
        let source = originalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else {
            errorMessage = String(localized: "沒有原文可送出。")
            isStreaming = false
            return
        }
        settings.lastMode = mode
        let generationSource = originalText
        let generationMode = mode
        let generationTone = writingTone(for: originalText)
        let generationLanguage: TranslationLanguage? = mode == .translate ? settings.translationLanguage : nil
        // The text may have been edited while the engine was prepared.
        liveRequested = panelRequestKey
        let ticket = tickets.issue()
        errorMessage = nil
        var staleResult = live && !resultText.isEmpty
        if !staleResult { resultText = "" }
        generated = nil
        clearTranslation()
        lastUsage = nil
        isStreaming = true
        // A newer request (live output starts one while this runs) owns the flag by now.
        defer { if tickets.isCurrent(ticket) { isStreaming = false } }
        var usedMemoryIDs: [UUID] = []
        var isSuggestion = true
        let model: String
        guard let kind = route.providerKind else { return }
        let started = ContinuousClock.now
        var outcome = "streamed"
        do {
            let config = try settings.runtimeConfig(for: kind)
            model = config.model
            Self.logWriteStart(config, mode: generationMode, tone: generationTone, characters: source.count, background: false)
            let onDevice = route == .appleIntelligence
            let resolved = settings.resolvedPrompt(for: generationMode, tone: generationTone, provider: kind)
            let profile = resolved.profile
            let effort: ReasoningEffort = forceLowReasoning ? .low : settings.reasoningEffort
            let systemPrompt = resolved.baseText(terse: forceLowReasoning)
            let personalized = await personalize(
                systemPrompt, for: generationSource, mode: generationMode, tone: generationTone, english: profile.isEnglish,
                translationLanguage: generationLanguage
            )
            if Task.isCancelled { return }
            usedMemoryIDs = personalized.usedMemoryIDs
            if onDevice || Self.guardsLocally(mode: generationMode, tone: generationTone, prompt: resolved, source: generationSource) {
                let written = try await writeGuarded(
                    onDevice: onDevice, config: config, systemPrompt: personalized.systemPrompt, source: generationSource,
                    mode: generationMode, tone: generationTone, reasoningEffort: effort
                ) { [weak self] usage in
                    if self?.tickets.isCurrent(ticket) == true { self?.lastUsage = usage }
                }
                // A newer request (or a cancel) owns the screen now: this answer is dropped.
                guard !Task.isCancelled, tickets.isCurrent(ticket) else { return }
                resultText = written.text
                outcome = written.outcome.diagnosticName
                statusNote = Self.note(for: written.outcome)
                isSuggestion = Self.isSuggestion(written.outcome)
            } else {
                let request = ChatRequest(
                    model: config.model,
                    systemPrompt: resolved.needsLanguageHint
                        ? WritingPromptComposer.withLanguageLine(personalized.systemPrompt, for: generationSource, mode: generationMode, tone: generationTone)
                        : personalized.systemPrompt,
                    userText: generationSource,
                    reasoningEffort: effort,
                    temperature: Self.rewriteTemperature(for: config.kind)
                )
                let stream = try llm.stream(config: config, request: request)
                for try await event in stream {
                    if Task.isCancelled { break }
                    switch event {
                    case .text(let token):
                        if staleResult {
                            resultText = ""
                            staleResult = false
                        }
                        resultText.append(token)
                    case .usage(let usage):
                        lastUsage = usage
                    }
                }
                if staleResult, !Task.isCancelled { resultText = "" }
            }
        } catch is CancellationError {
            return
        } catch {
            guard tickets.isCurrent(ticket) else { return }
            DiagnosticLog.shared.log("write", "failed \(DiagnosticLog.describe(error))")
            // What streamed in before the error is a cut-off answer, not a suggestion.
            resultText = ""
            errorMessage = error.localizedDescription
            return
        }
        if !Task.isCancelled, tickets.isCurrent(ticket) {
            Self.logWriteDone(characters: resultText.count, outcome: outcome, since: started)
        }
        if !Task.isCancelled, tickets.isCurrent(ticket), errorMessage == nil,
           !resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if isSuggestion {
                generated = GeneratedSuggestion(
                    source: generationSource, text: resultText, mode: generationMode, tone: generationTone,
                    usedMemoryIDs: usedMemoryIDs, provider: kind, model: model, translationLanguage: generationLanguage
                )
            }
            if !live { scheduleTranslationOfResult() }
        }
    }

    private func runTestConnection() async {
        let generation = providerGeneration
        let route: WritingEngineRoute
        do {
            route = try await prepareEngine()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        testOutput = ""
        errorMessage = nil
        lastUsage = nil
        isStreaming = true
        defer { if generation == providerGeneration { isStreaming = false } }
        do {
            guard let kind = route.providerKind else { return }
            let config = try settings.runtimeConfig(for: kind)
            let request = ChatRequest(
                model: config.model,
                systemPrompt: "Reply with the single word pong. No other text.",
                userText: "ping",
                maxTokens: 64,
                reasoningEffort: settings.reasoningEffort
            )
            let stream = try llm.stream(config: config, request: request)
            for try await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .text(let token):
                    testOutput.append(token)
                case .usage(let usage):
                    lastUsage = usage
                }
            }
            try checkProviderGeneration(generation)
            if testOutput.isEmpty {
                errorMessage = String(localized: "連線成功但沒有收到正文（可能全是 reasoning）。")
            }
        } catch {
            guard !Task.isCancelled, generation == providerGeneration else { return }
            errorMessage = error.localizedDescription
        }
    }
}

import AppKit
import Foundation
import LintCore
import Observation
import SwiftUI

@MainActor
@Observable
final class AppModel: NSObject, NSWindowDelegate {
    let settings: SettingsStore
    let updates: UpdateCoordinator
    let capture = TextCaptureService()
    let llm: LLMService
    let memory = MemoryCoordinator()
    let localAI: LocalAISetupCoordinator
    let appleIntelligence = SystemAppleIntelligence()
    let panel: FloatingPanelController
    var accessibilityTrusted = AccessibilityPermission.isTrusted
    /// The pane the settings window shows; a menu item can open it on a given pane.
    var settingsPane: SettingsPane = .general
    /// Set to a new value to make the general pane scroll to its update section once it appears.
    var scrollToUpdateSectionRequest: UUID?
    private var settingsWindow: NSWindow?
    private var localAISetupWindow: NSWindow?
    private var selectionMonitor: SelectionMonitor?
    /// What Lint does differently per app (observation mode), by bundle ID, as dreaming last wrote
    /// it. Empty while the mode is off: nothing is adjusted then.
    private(set) var appAdjustments: [String: AppAdjustment] = [:]

    override init() {
        let settings = SettingsStore()
        self.settings = settings
        let server = LocalLlamaServerManager.shared
        llm = LLMService(localModel: LocalModelAccess(key: server.serverKey) { port in
            try await server.authorizeRequest(port: port)
        })
        updates = UpdateCoordinator(settings: settings)
        let localAI = LocalAISetupCoordinator(
            configuration: { settings.localAIConfiguration },
            server: LocalLlamaServerManager.shared,
            accessibilityTrusted: AccessibilityPermission.isTrusted
        )
        self.localAI = localAI
        let viewModel = FloatingPanelViewModel(
            settings: settings, capture: capture, llm: llm, memory: memory, localAI: localAI,
            appleIntelligence: appleIntelligence
        )
        self.panel = FloatingPanelController(viewModel: viewModel)
        super.init()
        server.onInference = { [weak localAI] in localAI?.inferenceStarted() }
        server.onStatusChange = { [weak localAI] status in localAI?.serverStatusChanged(status) }
        localAI.setManagedServerNeeded(settings.providerKind.mayUseManagedLocalServer)
        settings.onPromptsChanged = { [weak viewModel] in viewModel?.cancelForProviderChange() }
        viewModel.onOpenLocalAISetup = { [weak self] in self?.presentLocalAISetup() }
        viewModel.onOpenModelSettings = { [weak self] in self?.openSettings() }
        viewModel.learnedTone = { [weak self] bundle in bundle.flatMap { self?.appAdjustments[$0] }?.tone }
        viewModel.onToneChosen = { [weak self] bundle in self?.forgetAdjustment(for: bundle, quiet: false, tone: true) }
        let monitor = SelectionMonitor(
            settings: settings,
            capture: capture,
            onSuggest: { [weak self] result in
                self?.panel.showSelectionChip(result)
            },
            onCleared: { [weak self] in
                // Only dismiss the small chip — never the suggestion bubble
                // (clicking the bubble clears selection and would race Replace).
                self?.panel.dismissChip()
            },
            onTyping: { [weak self] in
                self?.panel.viewModel.warmUpIfIdle()
            },
            isQuietApp: { [weak self] bundle in
                bundle.flatMap { self?.appAdjustments[$0] }?.quiet ?? false
            }
        )
        self.selectionMonitor = monitor
        settings.onUpdatePreferenceChanged = { [weak self] in
            self?.updates.preferencesChanged()
        }
        settings.onCaptureWatchChanged = { [weak monitor] in
            monitor?.applyWatchSettings()
        }
        InteractionAnchor.start()
        panel.onBubbleVisibilityChange = { [weak self, weak monitor] visible in
            monitor?.isPaused = visible
            if !visible {
                self?.restoreAccessoryIfNeeded()
            }
        }
        monitor.applyWatchSettings()
        Task {
            await self.memory.prepare(config: self.settings.memoryConfig)
            await self.refreshAppAdjustments()
        }
        Task { await self.ensureLocalServerIfNeeded() }
    }

    /// Reads what Lint does differently per app. Dreaming writes it in the background, so this is
    /// read again every minute (`startPolling`), and at once after the user changed something.
    func refreshAppAdjustments() async {
        guard settings.memoryConfig.observation else {
            appAdjustments = [:]
            return
        }
        appAdjustments = Dictionary(
            await memory.appAdjustments().map { ($0.app, $0) }, uniquingKeysWith: { first, _ in first }
        )
    }

    /// The user wants this app back to normal (see `MemoryCoordinator.forget`). Applied at once.
    func forgetAdjustment(for bundle: String?, quiet: Bool, tone: Bool) {
        guard let bundle, var adjustment = appAdjustments[bundle] else { return }
        guard (quiet && adjustment.quiet) || (tone && adjustment.tone != nil) else { return }
        if quiet { adjustment.quiet = false }
        if tone { adjustment.tone = nil }
        appAdjustments[bundle] = adjustment.quiet || adjustment.tone != nil ? adjustment : nil
        DiagnosticLog.shared.log("observe", "forgot quiet=\(quiet) tone=\(tone) app=\(bundle)")
        Task { await memory.forget(app: bundle, quiet: quiet, tone: tone) }
    }

    /// Apple Intelligence takes the requests: Lint's local AI is neither checked nor started for it.
    var usesAppleIntelligence: Bool {
        WritingEngineRouter.route(
            selected: settings.providerKind, apple: appleIntelligence.currentStatus(), localAIReady: false
        ) == .appleIntelligence
    }

    /// Where requests go now, for the menu bar.
    var writingRoute: WritingEngineRoute {
        WritingEngineRouter.route(
            selected: settings.providerKind, apple: appleIntelligence.currentStatus(),
            localAIReady: localAI.runtimeReady && localAI.modelReady
        )
    }

    /// The local model's state for the menu bar, or nil when the requests do not go to it. A download
    /// is shown whichever way they go.
    var localModelActivity: LocalModelActivity? {
        if localAI.downloadState.isActive { return localAI.activity }
        return writingRoute == .provider(.localLlama) ? localAI.activity : nil
    }

    // A key-path binding avoids the Swift 6.3 IRGen crash adapting an isolated setter.
    var selectedProvider: ProviderKind {
        get { settings.providerKind }
        set { selectProvider(newValue) }
    }

    /// All source pickers enter here, so outstanding work and the owned server change together.
    func selectProvider(_ kind: ProviderKind) {
        guard kind != settings.providerKind else { return }
        panel.viewModel.cancelForProviderChange()
        settings.providerKind = kind
        localAI.setManagedServerNeeded(kind.mayUseManagedLocalServer)
    }

    func useAppleIntelligence() {
        selectProvider(.appleIntelligence)
    }

    /// A model Lint manages, picked from the menu bar, is used from now on. One that is not installed
    /// is downloaded only after the user agreed to its size; picking the model in use does nothing,
    /// unless it still has to be downloaded.
    func useLocalModel(_ model: ModelDescriptor) {
        let changed = settings.localModelSource != .managed || settings.localManagedModelID != model.id
        let installed = localAI.isInstalled(model)
        if !changed, settings.providerKind == .localLlama, installed || localAI.downloadState.isActive { return }
        if !installed, !confirmDownload(of: model) { return }
        if settings.providerKind != .localLlama { selectProvider(.localLlama) }
        settings.localModelSource = .managed
        settings.localManagedModelID = model.id
        Task { await localAI.useManagedModel(changed: changed) }
    }

    /// The same size and free space that Settings shows before a download.
    private func confirmDownload(of model: ModelDescriptor) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "下載模型？")
        alert.informativeText = LocalServerSection.downloadConfirmation(for: model)
        if model.memoryClass == .large {
            alert.alertStyle = .warning
            alert.informativeText += "\n\n" + LocalServerSection.largeModelWarning
        }
        alert.addButton(withTitle: String(localized: "下載並安裝"))
        alert.addButton(withTitle: String(localized: "取消")).keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Whether to offer Lint's local AI setup (menu item, first launch). Never downloads anything.
    var offersLocalAISetup: Bool {
        guard !usesAppleIntelligence else { return false }
        return WritingEngineRouter.offersLocalAISetup(
            selected: settings.providerKind, apple: appleIntelligence.currentStatus(),
            localAIReady: !localAI.needsSetup
        ) || (settings.providerKind == .localLlama && !localAI.isSetupComplete)
    }

    /// The first-run guide was closed before it was done: Settings and the hotkeys show it instead.
    var onboardingPending: Bool {
        WritingEngineRouter.onboardingPending(
            selected: settings.providerKind, apple: appleIntelligence.currentStatus(),
            localAIReady: !localAI.needsSetup, accessibilityTrusted: AccessibilityPermission.isTrusted
        )
    }

    /// At launch: look at what local AI still needs, and start the server if it is ready to start.
    func ensureLocalServerIfNeeded() async {
        guard !usesAppleIntelligence else { return }
        await localAI.refresh()
        let route = WritingEngineRouter.route(
            selected: settings.providerKind, apple: appleIntelligence.currentStatus(),
            localAIReady: localAI.runtimeReady && localAI.modelReady
        )
        guard settings.wantsManagedLocalServer(for: route), !localAI.needsSetup else { return }
        do {
            try await localAI.ensureServerRunning()
        } catch {
            // Non-fatal at launch — the request path will surface the error.
            DiagnosticLog.shared.log("server", "not started at launch \(DiagnosticLog.describe(error))")
        }
    }

    func stopManagedLocalServerIfNeeded() {
        localAI.stopManagedServer()
    }

    /// First launch: the Local AI setup screen if the local model still has to be installed (unless
    /// the user said "Later"), otherwise the old behaviour of opening Settings when Accessibility is off.
    func presentInitialOnboarding() async {
        if !usesAppleIntelligence { await localAI.refresh() }
        let offersSetup = !usesAppleIntelligence && WritingEngineRouter.offersLocalAISetup(
            selected: settings.providerKind, apple: appleIntelligence.currentStatus(), localAIReady: !localAI.needsSetup
        )
        if offersSetup, !settings.localAISetupDeferred {
            presentLocalAISetup()
        } else if !AccessibilityPermission.isTrusted {
            openSettings()
        }
    }

    func presentLocalAISetup() {
        if localAISetupWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = String(localized: "設定本機 AI")
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: LocalAISetupView(app: self, onClose: { [weak self] in
                self?.localAISetupWindow?.close()
            }))
            window.delegate = self
            window.center()
            localAISetupWindow = window
        }
        panel.dismissBubble()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        localAISetupWindow?.makeKeyAndOrderFront(nil)
    }

    func runCapture() {
        if onboardingPending { return presentLocalAISetup() }
        panel.run()
    }

    /// ⌥⌘K — run the pending chip / focused field check without clicking. Asking for a suggestion in
    /// an app that had gone quiet says that Lint is wanted there again.
    func runCheckHotkey() {
        if onboardingPending { return presentLocalAISetup() }
        forgetAdjustment(for: NSWorkspace.shared.frontmostApplication?.bundleIdentifier, quiet: true, tone: false)
        panel.activateCheckFromHotkey(capture: capture)
    }

    /// Quit and reopen this app bundle (e.g. to apply a new UI language).
    func relaunch() {
        // Wait for this process to exit first, since `applicationWillTerminate` needs time to stop
        // the managed llama-server. Even then LaunchServices can lag behind the exit and fail a
        // plain `open` with -600, so use `-n` and retry.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "while kill -0 \"$1\" 2>/dev/null; do sleep 0.1; done; "
                + "for i in 1 2 3 4 5 6 7 8 9 10; do open -n \"$0\" && exit 0; sleep 0.5; done",
            Bundle.main.bundlePath, String(ProcessInfo.processInfo.processIdentifier),
        ]
        do {
            try process.run()
        } catch {
            DiagnosticLog.shared.log("app", "relaunch failed \(DiagnosticLog.describe(error))")
            return
        }
        NSApp.terminate(nil)
    }

    func startPolling() {
        Task { [weak self] in
            var seconds = 0
            while let self {
                self.accessibilityTrusted = AccessibilityPermission.isTrusted
                self.localAI.setAccessibilityTrusted(self.accessibilityTrusted)
                self.updates.installIfWaiting(panelVisible: self.panel.isVisible)
                // The engine can change without a setting changing (Automatic, a model download).
                seconds += 1
                if seconds % 60 == 0 { await self.refreshAppAdjustments() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Shows the first-run guide instead while it is pending, unless the guide itself sends the user here.
    func openSettings(pane: SettingsPane? = nil, scrollToUpdateSection: Bool = false, skippingOnboarding: Bool = false) {
        if !skippingOnboarding, onboardingPending { return presentLocalAISetup() }
        if let pane { settingsPane = pane }
        if scrollToUpdateSection { scrollToUpdateSectionRequest = UUID() }
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = String(localized: "Lint 設定")
            window.contentMinSize = NSSize(width: 680, height: 460)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView(app: self))
            window.delegate = self
            window.center()
            settingsWindow = window
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func restoreAccessoryIfNeeded() {
        let panelVisible = panel.isVisible
        let settingsVisible = settingsWindow?.isVisible == true
        let setupVisible = localAISetupWindow?.isVisible == true
        if !settingsVisible && !setupVisible && !panelVisible {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func windowWillClose(_ notification: Notification) {
        restoreAccessoryIfNeeded()
    }
}

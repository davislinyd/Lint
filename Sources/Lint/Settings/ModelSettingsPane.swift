import AppKit
import LintCore
import SwiftUI

struct ModelSettingsPane: View {
    var app: AppModel
    private var isOnDeviceChoice: Bool {
        app.settings.providerKind == .automatic || app.settings.providerKind == .appleIntelligence
    }

    var body: some View {
        Form {
            providerSection
            if isOnDeviceChoice {
                AppleIntelligenceSection(app: app)
            }
            if app.settings.providerKind == .localLlama {
                LocalServerSection(app: app)
            }
            connectionSection
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var providerSection: some View {
        Section {
            Picker(
                "來源",
                selection: Binding(
                    get: { app.settings.providerKind }, set: app.selectProvider
                )
            ) {
                ForEach(ProviderKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }

            if app.settings.providerKind == .localLlama { reasoningPicker }
            if app.settings.showRetiredSourceNotice {
                LabeledContent {
                    Button("關閉") { app.settings.showRetiredSourceNotice = false }
                } label: {
                    Text("舊版模型來源已停止支援，已切換至「自動」。")
                }
            }
        } header: {
            Text("模型來源")
        } footer: {
            providerFooter
        }
    }

    @ViewBuilder
    private var providerFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch app.settings.providerKind {
            case .automatic:
                Text("Apple Intelligence 可以使用時就用它；不能用時，改用已經設定好的 Lint 本機 AI。不會因此自動下載模型。")
            case .appleIntelligence:
                Text("使用 macOS 內建的裝置端模型，不需要另外下載模型。")
            case .localLlama:
                Text("使用 Lint 下載到這台 Mac 的本機模型，記憶體與磁碟用量較高。")
            }
        }
        .sectionNote()
    }

    private var reasoningPicker: some View {
        Picker("Reasoning Effort", selection: Bindable(app.settings).reasoningEffort) {
            ForEach(ReasoningEffort.allCases) { effort in
                Text(effort.title).tag(effort)
            }
        }
    }

    @ViewBuilder
    private var connectionSection: some View {
        let viewModel = app.panel.viewModel
        Section {
            LabeledContent {
                HStack {
                    if viewModel.isStreaming {
                        ProgressView()
                            .controlSize(.small)
                    }
                    if !viewModel.testOutput.isEmpty {
                        Text(viewModel.testOutput)
                            .font(.body.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                            .help(viewModel.testOutput)
                    }
                    Button("測試連線") {
                        viewModel.testConnection()
                    }
                    .disabled(viewModel.isStreaming)
                }
            } label: {
                Text("送出 ping 確認模型可回應")
            }
            if let error = viewModel.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        } header: {
            Text("連線測試")
        }
    }
}

/// Apple Intelligence's state for the Automatic and Apple Intelligence choices, and for Automatic
/// what it falls back to. Reading the status is cheap; it never starts a request or a download.
private struct AppleIntelligenceSection: View {
    var app: AppModel

    var body: some View {
        // `SystemLanguageModel` is observable, so this updates when the model finishes downloading.
        let status = app.appleIntelligence.currentStatus()
        Section {
            LabeledContent("Apple Intelligence") {
                if status.isAvailable {
                    Label("可以使用", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("無法使用", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            if !status.isAvailable {
                Text(status.userMessage).sectionNote()
            }
            if app.settings.providerKind == .automatic {
                LabeledContent("Lint 本機 AI（備援）") {
                    if app.localAI.hasChecked, app.localAI.runtimeReady, app.localAI.modelReady {
                        Text("已安裝")
                    } else {
                        HStack {
                            Text("未安裝").foregroundStyle(.secondary)
                            Button("設定本機 AI…") { app.presentLocalAISetup() }
                        }
                    }
                }
            }
        } header: {
            Text("AI 引擎")
        } footer: {
            Text("Apple Intelligence 只使用這台 Mac 上的裝置端模型：Lint 不會把文字送到 Apple 的伺服器或 Private Cloud Compute。")
                .sectionNote()
        }
        .task {
            if app.settings.providerKind == .automatic { await app.localAI.refresh() }
        }
    }
}

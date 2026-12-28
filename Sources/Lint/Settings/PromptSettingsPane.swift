import LintCore
import SwiftUI

struct PromptSettingsPane: View {
    var app: AppModel
    @State private var mode: WritingMode = .proofread
    @State private var tone: WritingTone = .preserve
    @State private var editingSource: ProviderKind = .appleIntelligence

    private var isOverridden: Bool {
        app.settings.isSystemPromptOverridden(for: mode, tone: tone, provider: editingSource)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("編輯來源", selection: $editingSource) {
                ForEach([ProviderKind.appleIntelligence, .localLlama]) { source in
                    Text(source.title).tag(source)
                }
            }
            .pickerStyle(.menu)
            Text("只編輯提示詞，不切換模型。自動模式依實際使用的 Apple 或本機來源套用。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Picker("模式", selection: $mode) {
                    ForEach(WritingMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .onChange(of: mode) {
                    if mode.supportsTone, !mode.promptTones.contains(tone) { tone = .preserve }
                }
                if mode.supportsTone {
                    Picker("語氣", selection: $tone) {
                        ForEach(mode.promptTones) { tone in
                            Text(tone.title).tag(tone)
                        }
                    }
                    .pickerStyle(.menu)
                    .fixedSize()
                }
                Spacer()
                HStack(spacing: 6) {
                    StatusDot(color: isOverridden ? .orange : .green)
                    Text(isOverridden ? String(localized: "已自訂") : String(localized: "使用內建預設"))
                        .foregroundStyle(.secondary)
                }
            }

            if mode == .custom {
                VStack(alignment: .leading, spacing: 6) {
                    Text("共用額外指示")
                    CodeEditor(text: Bindable(app.settings).customPrompt)
                        .frame(height: 80)
                    Text("若下方 System Prompt 已自訂覆寫，以覆寫內容為準。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("System Prompt")
                CodeEditor(text: systemPromptBinding)
                    .frame(minHeight: 160, maxHeight: .infinity)
                HStack {
                    Text("每個來源、模式與語氣可分開覆寫。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("恢復內建預設") {
                        app.settings.resetSystemPromptOverride(for: mode, tone: tone, provider: editingSource)
                    }
                    .disabled(!isOverridden)
                }
            }
        }
        .padding(20)
        .onAppear {
            let selected = app.settings.providerKind
            editingSource = selected == .automatic ? .appleIntelligence : selected
        }
    }

    private var systemPromptBinding: Binding<String> {
        Binding(
            get: { app.settings.resolvedPrompt(for: mode, tone: tone, provider: editingSource).text },
            set: { app.settings.setSystemPromptOverride($0, for: mode, tone: tone, provider: editingSource) }
        )
    }
}

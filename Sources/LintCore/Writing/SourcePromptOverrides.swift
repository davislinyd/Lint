import Foundation

public struct ResolvedWritingPrompt: Equatable, Sendable {
    public let text: String
    public let profile: WritingPromptProfile
    public let isOverride: Bool
    /// A custom prompt has no built-in template version.
    public var version: String? { isOverride ? nil : profile.version }

    public var needsLanguageHint: Bool { !isOverride && profile.needsLanguageHint }

    public func baseText(terse: Bool) -> String {
        terse && profile == .standard && !isOverride ? text + "\n回覆只要修正後的全文，不要解釋。" : text
    }
}

/// Source-scoped full overrides. Persistence is injected so tests never read the app's preferences.
@MainActor
public final class SourcePromptOverrides {
    public static let storageKey = "app.lint.sourceSystemPromptOverrides"
    public static let migrationKey = "app.lint.migratedSourceSystemPromptOverrides"
    private let defaults: UserDefaults
    public private(set) var values: [String: [String: String]]

    public init(defaults: UserDefaults, legacy: [String: String]) {
        self.defaults = defaults
        var values = defaults.dictionary(forKey: Self.storageKey) as? [String: [String: String]] ?? [:]
        if !defaults.bool(forKey: Self.migrationKey) {
            for provider in ProviderKind.allCases where provider != .automatic {
                for (key, value) in legacy where !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if values[provider.rawValue]?[key] == nil { values[provider.rawValue, default: [:]][key] = value }
                }
            }
            defaults.set(values, forKey: Self.storageKey)
            defaults.set(true, forKey: Self.migrationKey)
        }
        self.values = values
    }

    public func resolve(
        provider: ProviderKind, mode: WritingMode, tone: WritingTone, customPrompt: String,
        translationLanguage: TranslationLanguage
    ) -> ResolvedWritingPrompt {
        precondition(provider != .automatic, "Resolve Automatic before selecting a prompt")
        let profile = WritingPromptProfile.for(provider: provider)
        if let value = override(provider: provider, mode: mode, tone: tone) {
            return ResolvedWritingPrompt(text: value, profile: profile, isOverride: true)
        }
        return ResolvedWritingPrompt(
            text: WritingPromptComposer.compose(
                mode: mode, tone: tone, customPrompt: customPrompt, profile: profile,
                translationLanguage: translationLanguage
            ), profile: profile, isOverride: false
        )
    }

    public func override(provider: ProviderKind, mode: WritingMode, tone: WritingTone) -> String? {
        guard let value = values[provider.rawValue]?[WritingPromptComposer.overrideKey(mode: mode, tone: tone)],
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    @discardableResult
    public func set(_ text: String?, provider: ProviderKind, mode: WritingMode, tone: WritingTone) -> Bool {
        precondition(provider != .automatic)
        let key = WritingPromptComposer.overrideKey(mode: mode, tone: tone)
        let value = text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        guard values[provider.rawValue]?[key] != value else { return false }
        values[provider.rawValue, default: [:]][key] = value
        defaults.set(values, forKey: Self.storageKey)
        return true
    }
}

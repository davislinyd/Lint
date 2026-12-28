import XCTest
@testable import LintCore

final class SourcePromptOverridesTests: XCTestCase {
    @MainActor
    func testLegacyMigrationPreservesExistingValuesAndNeverResurrectsAReset() throws {
        let name = "source-prompts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let key = WritingPromptComposer.overrideKey(mode: .proofread, tone: .preserve)
        defaults.set(["appleIntelligence": [key: "Apple task"], "openaiCompatible": [key: "Old endpoint task"]], forKey: SourcePromptOverrides.storageKey)
        let store = SourcePromptOverrides(defaults: defaults, legacy: [key: "Legacy task", "custom": "  "])
        for source in ProviderKind.allCases where source != .automatic {
            XCTAssertEqual(store.override(provider: source, mode: .proofread, tone: .preserve),
                           source == .appleIntelligence ? "Apple task" : "Legacy task")
            XCTAssertNil(store.override(provider: source, mode: .custom, tone: .preserve))
        }
        XCTAssertNil(store.values[ProviderKind.automatic.rawValue])
        XCTAssertTrue(store.set(nil, provider: .localLlama, mode: .proofread, tone: .preserve))
        let restarted = SourcePromptOverrides(defaults: defaults, legacy: [key: "Legacy task"])
        XCTAssertNil(restarted.override(provider: .localLlama, mode: .proofread, tone: .preserve))
        XCTAssertEqual(restarted.override(provider: .appleIntelligence, mode: .proofread, tone: .preserve), "Apple task")
        XCTAssertEqual(restarted.values["openaiCompatible"]?[key], "Old endpoint task")
    }

    @MainActor
    func testSourcesAndTaskKeysAreIndependentAndPersist() throws {
        let name = "source-prompts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = SourcePromptOverrides(defaults: defaults, legacy: [:])
        XCTAssertTrue(store.set("Only this source", provider: .appleIntelligence, mode: .translate, tone: .formal))
        XCTAssertFalse(store.set("Only this source", provider: .appleIntelligence, mode: .translate, tone: .formal))
        let restarted = SourcePromptOverrides(defaults: defaults, legacy: [:])
        let resolved = restarted.resolve(provider: .appleIntelligence, mode: .translate, tone: .formal,
                                         customPrompt: "", translationLanguage: .traditionalChinese)
        XCTAssertEqual(resolved.text, "Only this source")
        XCTAssertTrue(resolved.isOverride)
        XCTAssertNil(resolved.version)
        XCTAssertEqual(resolved.baseText(terse: true), resolved.text)
        XCTAssertFalse(resolved.needsLanguageHint)
        XCTAssertNil(restarted.override(provider: .localLlama, mode: .translate, tone: .formal))
        XCTAssertNil(restarted.override(provider: .appleIntelligence, mode: .translate, tone: .preserve))
        XCTAssertTrue(restarted.set(" \n", provider: .appleIntelligence, mode: .translate, tone: .formal))
        XCTAssertFalse(restarted.resolve(provider: .appleIntelligence, mode: .translate, tone: .formal,
                                        customPrompt: "", translationLanguage: .traditionalChinese).isOverride)
    }

    @MainActor
    func testAutomaticUsesTheResolvedSourceAndKeepsBuiltInTemplates() throws {
        let name = "source-prompts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = SourcePromptOverrides(defaults: defaults, legacy: [:])
        store.set("Local only", provider: .localLlama, mode: .proofread, tone: .preserve)
        for available in [true, false] {
            let route = WritingEngineRouter.route(selected: .automatic, apple: available ? .available : .unsupportedOS,
                                                  localAIReady: true)
            let source = try XCTUnwrap(route.providerKind)
            let resolved = store.resolve(provider: source, mode: .proofread, tone: .preserve,
                                         customPrompt: "", translationLanguage: .traditionalChinese)
            if available {
                XCTAssertEqual(resolved.text, WritingPromptComposer.compose(mode: .proofread, tone: .preserve,
                               customPrompt: "", profile: .english(.appleOnDevice)))
                XCTAssertEqual(resolved.version, "english-19")
            } else {
                XCTAssertEqual(resolved.text, "Local only")
            }
        }
    }

    func testPromptRevisionInvalidatesPrefetchAndLateTickets() {
        func key(_ revision: UInt64) -> WritingRequestKey {
            WritingRequestKey(source: "Text", mode: .proofread, tone: .preserve,
                              customPrompt: "", promptRevision: revision)
        }
        XCTAssertNotEqual(key(1), key(2))
        var tickets = WritingRequestTickets()
        let old = tickets.issue()
        tickets.invalidate()
        XCTAssertFalse(tickets.isCurrent(old))
        let current = tickets.issue()
        XCTAssertTrue(tickets.isCurrent(current))
    }
}

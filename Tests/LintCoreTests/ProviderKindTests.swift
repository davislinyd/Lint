import XCTest
@testable import LintCore

final class ProviderKindTests: XCTestCase {
    func testOnlyOnDeviceChoicesAreSelectable() {
        XCTAssertEqual(ProviderKind.allCases, [.automatic, .appleIntelligence, .localLlama])
    }

    func testLegacySourcesMigrateToAutomaticOnce() {
        for raw in ["openai", "openaiCompatible", "anthropic", "gemini", "chatgptAccount"] {
            let replacement = WritingEngineMigration.replacingRetiredProvider(raw)
            XCTAssertEqual(replacement, .automatic, raw)
            XCTAssertNil(WritingEngineMigration.replacingRetiredProvider(replacement?.rawValue))
        }
        for kind in ProviderKind.allCases {
            XCTAssertNil(WritingEngineMigration.replacingRetiredProvider(kind.rawValue))
        }
        XCTAssertNil(WritingEngineMigration.replacingRetiredProvider(nil))
    }
}

import XCTest
@testable import LintCore

final class GeneralEditorPromptTests: XCTestCase {
    func testGeneralProfileDoesNotInheritSmallModelLanguageHints() {
        XCTAssertTrue(WritingPromptProfile.generalEditor.isEnglish)
        XCTAssertFalse(WritingPromptProfile.generalEditor.needsLanguageHint)
        XCTAssertEqual(WritingPromptProfile.generalEditor.version, "general-editor-1")
        XCTAssertEqual(WritingPromptProfile.english(.localModel).version, "english-19")
        XCTAssertTrue(WritingPromptProfile.english(.appleOnDevice).needsLanguageHint)
    }

    func testTasksHaveIndependentContractsAndCustomTaskIsNotForcedToProofread() {
        func prompt(_ mode: WritingMode, _ tone: WritingTone = .preserve, custom: String = "") -> String {
            WritingPromptComposer.compose(mode: mode, tone: tone, customPrompt: custom, profile: .generalEditor)
        }
        XCTAssertTrue(prompt(.proofread).contains("Change only what is wrong"))
        XCTAssertEqual(prompt(.proofread).components(separatedBy: "Text:").count, 3)
        XCTAssertTrue(prompt(.proofread, .native).contains("whatever the input language"))
        XCTAssertFalse(prompt(.proofread, .native).contains("Never translate the text"))
        XCTAssertTrue(prompt(.proofread, .concise).contains("not a summary"))
        XCTAssertTrue(prompt(.translate).contains("Taiwan vocabulary"))
        let custom = prompt(.custom, custom: "Write a two-line poem.")
        XCTAssertTrue(custom.contains("Write a two-line poem."))
        XCTAssertFalse(custom.contains("Correct grammar"))
        XCTAssertFalse(custom.contains("Change only what is wrong"))
    }

    func testLocalProviderTransmitsTheResolvedPromptWithoutModification() throws {
        let prompt = WritingPromptComposer.compose(mode: .proofread, tone: .preserve,
                                                   customPrompt: "", profile: .generalEditor)
        let chat = ChatRequest(model: "example-model", systemPrompt: prompt, userText: "The package have arrived.")
        let request = try LlamaServerProvider(port: 8000, apiKey: "").makeURLRequest(chat)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual((body["messages"] as? [[String: String]])?.first?["content"], prompt)
    }
}

import Foundation
import XCTest

@testable import LintCore

final class RuntimeBenchmarkExportTests: XCTestCase {
    /// Export actual application prompts for the independent latency/resource harness.
    func testExportRequests() throws {
        let destination = ProcessInfo.processInfo.environment["LINT_BENCH_EXPORT"]
        try XCTSkipIf(destination == nil, "set LINT_BENCH_EXPORT to export benchmark requests")
        let profile = WritingPromptProfile.english(.localModel)
        let fixtures = try WritingEvalFixtures.load()
        var requests: [[String: Any]] = fixtures.cases.map { fixture in
            [
                "id": fixture.id, "category": fixture.category, "input": fixture.input,
                "systemPrompt": WritingPromptComposer.withLanguageLine(
                    fixture.systemPrompt(profile: profile), for: fixture.input,
                    mode: fixture.writingMode, tone: fixture.writingTone
                ),
                "maxTokens": 4096,
            ]
        }
        for (label, repetitions) in [("short", 1), ("paragraph", 8), ("long", 32)] {
            let input = (1...repetitions).map {
                "In draft \($0), Alice have reviewed the examples, but Bob need to check the schedule."
            }.joined(separator: " ")
            let base = WritingPromptComposer.compose(mode: .proofread, tone: .preserve, customPrompt: "", profile: profile)
            requests.append([
                "id": "latency-\(label)", "category": "latency", "input": input,
                "systemPrompt": WritingPromptComposer.withLanguageLine(base, for: input, mode: .proofread, tone: .preserve),
                "maxTokens": 2048,
            ])
        }
        let data = try JSONSerialization.data(withJSONObject: requests, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: URL(fileURLWithPath: XCTUnwrap(destination)), options: .atomic)
        XCTAssertEqual(requests.count, fixtures.cases.count + 3)
    }
}

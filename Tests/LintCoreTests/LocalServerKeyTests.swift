import XCTest

@testable import LintCore

final class LocalServerKeyTests: XCTestCase {
    func testAKeyIs32RandomBytesInBase64URL() {
        let keys = (0..<50).map { _ in LocalServerKey.generate().value }
        XCTAssertEqual(Set(keys).count, keys.count)
        for key in keys {
            XCTAssertEqual(key.count, 43)
            XCTAssertTrue(key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }, key)
        }
    }

    func testAKeyNeverShowsUpWhenPrintedOrLogged() {
        let key = LocalServerKey.generate()
        for text in ["\(key)", String(describing: key), String(reflecting: key), "\([key])", "\(Mirror(reflecting: key).children.map(\.value))"] {
            XCTAssertFalse(text.contains(key.value), text)
        }
    }

}

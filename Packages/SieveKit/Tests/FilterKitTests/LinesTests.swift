@testable import FilterKit
import XCTest

final class LinesTests: XCTestCase {
    func testLineSplitting() {
        let cases: [(input: String, expected: [Substring])] = [
            ("a\nb", ["a", "b"]),
            ("a\r\nb", ["a", "b"]),
            ("a\rb", ["a", "b"]),
            ("a\nb\r\nc\rd", ["a", "b", "c", "d"]),
            ("a", ["a"]),
            ("a\n", ["a"]),
            ("a\r", ["a"]),
            ("a\r\n", ["a"]),
            ("a\n\nb", ["a", "", "b"]),
            ("a\r\n\r\nb", ["a", "", "b"]),
            ("", []),
            ("é\n日本\r\nx", ["é", "日本", "x"]),
            ("\r\n\r\n", ["", ""]),
        ]

        for (input, expected) in cases {
            var lines: [Substring] = []
            input.forEachLine { lines.append($0) }
            XCTAssertEqual(lines, expected, String(reflecting: input))
        }
    }
}

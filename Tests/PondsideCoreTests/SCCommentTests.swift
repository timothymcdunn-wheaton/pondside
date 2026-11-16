import XCTest
@testable import PondsideCore

/// ⌘/ in the SuperCollider pane: comment selected lines out and back in.
final class SCCommentTests: XCTestCase {
    func testCommentsAtSharedIndentAndSkipsBlankLines() {
        let text = "(\n    x.play;\n\n        y.stop;\n)\n"
        let out = SCComment.toggle(text, lines: 1...3)
        XCTAssertEqual(out, "(\n    // x.play;\n\n    //     y.stop;\n)\n")
        XCTAssertEqual(SCComment.toggle(out, lines: 1...3), text)
    }

    func testMixedLinesAreCommentedRatherThanUncommented() {
        let text = "// a\nb\n"
        XCTAssertEqual(SCComment.toggle(text, lines: 0...1), "// // a\n// b\n")
    }

    func testUncommentsWithoutSpaceAndSingleLine() {
        XCTAssertEqual(SCComment.toggle("\t//x;\n", lines: 0...0), "\tx;\n")
        XCTAssertEqual(SCComment.toggle("a\nb\n", lines: 1...1), "a\n// b\n")
        XCTAssertEqual(SCComment.toggle("\n\n", lines: 0...1), "\n\n")
    }
}

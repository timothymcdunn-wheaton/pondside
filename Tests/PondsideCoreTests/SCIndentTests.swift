import XCTest
@testable import PondsideCore

/// ⌃I in the SuperCollider pane: indent by brackets, as the SuperCollider IDE does.
final class SCIndentTests: XCTestCase {
    func testBracketsIndentAndTopLevelBlocksDoNot() {
        let text = "(\ns.waitForBoot({\nx.play;\n{\ny\n}.fork;\n[1,\n2]\n});\n)\n"
        XCTAssertEqual(SCIndent.reindent(text), "(\ns.waitForBoot({\n    x.play;\n    {\n        y\n    }.fork;\n    [1,\n        2]\n});\n)\n")
        XCTAssertEqual(SCIndent.reindent(SCIndent.reindent(text)), SCIndent.reindent(text))
    }

    func testTabsStringsAndSelectedLines() {
        // The file's unit (a tab), a string over lines left alone, only lines 1–2 changed.
        let text = "f = {\n\tx = \"a\nb\";\ny\n};\n"
        XCTAssertEqual(SCIndent.reindent(text), "f = {\n\tx = \"a\nb\";\n\ty\n};\n")
        XCTAssertEqual(SCIndent.reindent("{\nx\ny\n}\n", lines: 1...1), "{\n    x\ny\n}\n")
    }
}

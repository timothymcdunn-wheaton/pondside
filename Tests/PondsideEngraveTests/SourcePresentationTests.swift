import XCTest
import PondsideCore
@testable import PondsideEngrave

final class SourcePresentationTests: XCTestCase {
    func testUnicodeSyntaxAndLinksUseUTF16AndAllowMissingEngraving() {
        let text = "% 𝄞\n{ c'4 }"
        let tree = SyntaxTree(text)
        let value = SourcePresentation.prepare(tree: tree, engraved: text, positions: [.init(line: 2, character: 2)])
        XCTAssertEqual(value.links.first?.offset, 7)
        XCTAssertEqual(value.syntax.first?.range, 0..<4)
        XCTAssertTrue(value.syntax.allSatisfy { $0.range.upperBound <= text.utf16.count })
        let unengraved = SourcePresentation.prepare(tree: tree, engraved: nil, positions: [])
        XCTAssertNil(unengraved.map)
        XCTAssertFalse(unengraved.syntax.isEmpty)
    }
}

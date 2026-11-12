import XCTest
@testable import PondsideCore

final class SCStructureTests: XCTestCase {
    func testBalancedCodeIgnoresQuotedBracketsCharactersAndNestedComments() {
        let text = #"([ { "})]"; '})]'; $); $\}; \symbol; /* ( /* [ */ } */ } ]) // ([{"#
        XCTAssertNil(SCStructure.issue(in: text))
    }

    func testMissingCallClosurePointsToCallRatherThanOuterMainBlock() {
        let text = """
        (
        s.waitForBoot({
        ~cue[\\cue17] = {
        ~later.(2, { ~ctl.(\\whisper, \\level, 1, 3);
        ~later.(5, { ~ctl.(\\whisper, \\level, 0, 3) });
        };
        });
        )
        """
        let issue = SCStructure.issue(in: text)
        XCTAssertEqual(issue?.position.line, 4)
        XCTAssertTrue(issue?.message.contains("expected ')' before '}' at line 7") == true)
    }

    func testInnermostUnclosedBlockAtEOF() {
        let issue = SCStructure.issue(in: "(\n~play = {\n  [1, 2")
        XCTAssertEqual(issue?.position.line, 3)
        XCTAssertEqual(issue?.position.column, 3)
        XCTAssertTrue(issue?.message.contains("expected ']' before the end") == true)
    }

    func testCrossedAndUnexpectedClosers() {
        let crossed = SCStructure.issue(in: "([)]")
        XCTAssertEqual(crossed?.position.offset, 1)
        XCTAssertTrue(crossed?.message.contains("expected ']' before ')'") == true)
        XCTAssertTrue(SCStructure.issue(in: "]")?.message.hasPrefix("Unexpected ']'") == true)
    }

    func testMissingBraceAndCRLFPosition() {
        let issue = SCStructure.issue(in: "(\r\n  { 1\r\n)")
        XCTAssertEqual(issue?.position.line, 2)
        XCTAssertEqual(issue?.position.column, 3)
        XCTAssertTrue(issue?.message.contains("expected '}' before ')' at line 3") == true)
    }

    func testUnterminatedLiteralsAreReportedBeforeTheirSwallowedBrackets() {
        XCTAssertTrue(SCStructure.issue(in: "(\n\"missing )")?.message.hasPrefix("Unterminated string opened at line 2") == true)
        XCTAssertTrue(SCStructure.issue(in: "'missing")?.message.hasPrefix("Unterminated quoted symbol") == true)
        XCTAssertTrue(SCStructure.issue(in: "/* a /* nested */")?.message.hasPrefix("Unterminated block comment") == true)
        XCTAssertNil(SCStructure.issue(in: #""escaped \" quote""#))
        XCTAssertNotNil(SCStructure.issue(in: #""escaped \""#))
    }
}

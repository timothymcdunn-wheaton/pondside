import Foundation
import XCTest
import PondsideCore
@testable import PondsideBridge

final class SourceSelectionTests: XCTestCase {
    private let score = URL(fileURLWithPath: "/project/score.ly")
    private let file = URL(fileURLWithPath: "/project/voice.ily")

    func testSingleLineAndPartialSelectionRetainsExactTextAndContext() throws {
        let text = "% 🎵\nvoice = { c4 d4 }\nother = { e1 }\n"
        let range = (text as NSString).range(of: "c4")
        let context = try XCTUnwrap(SourceSelectionContext.make(score: score, file: file, text: text, ranges: [range]))
        let selection = try XCTUnwrap(context["selections"]?.array?.first)
        XCTAssertEqual(context["requested_file"]?.string, file.path)
        XCTAssertEqual(context["score"]?.string, score.path)
        XCTAssertEqual(selection["text"]?.string, "c4")
        XCTAssertEqual(selection["location_utf16"]?.int, range.location)
        XCTAssertEqual(selection["length_utf16"]?.int, 2)
        XCTAssertEqual(selection["from_line"]?.int, 2)
        XCTAssertEqual(selection["to_line"]?.int, 2)
        XCTAssertEqual(selection["lines"]?.string, "2| voice = { c4 d4 }")
        XCTAssertTrue(selection["around"]?.string?.contains("3| other = { e1 }") == true)
    }

    func testSeparateSelectionsDoNotIncludeGapsAndTrailingNewlineDoesNotSelectNextLine() throws {
        let text = "c4\nd4\ne4\n"
        let context = try XCTUnwrap(SourceSelectionContext.make(score: score, file: file, text: text,
            ranges: [NSRange(location: 6, length: 3), NSRange(location: 0, length: 3)]))
        let selections = try XCTUnwrap(context["selections"]?.array)
        XCTAssertEqual(selections.count, 2)
        XCTAssertEqual(selections[0]["text"]?.string, "c4\n")
        XCTAssertEqual(selections[0]["to_line"]?.int, 1)
        XCTAssertEqual(selections[1]["text"]?.string, "e4\n")
        XCTAssertEqual(selections[1]["to_line"]?.int, 3)
    }

    func testCaretWhitespaceAndInvalidSelectionsHaveNoRequest() {
        for range in [NSRange(location: 0, length: 0), NSRange(location: 0, length: 3),
                      NSRange(location: NSNotFound, length: 1), NSRange(location: 4, length: Int.max)] {
            XCTAssertNil(SourceSelectionContext.make(score: score, file: file, text: " \n c4", ranges: [range]))
        }
    }

    func testSourceQuestionsAndFixesUseLilyPondSkillContractAndGuardedToolsOnEveryTurn() {
        for followUp in [false, true] {
            let prompt = AgentRun.graphicsPrompt(request: "Explain this syntax and fix the duration", context: "SOURCE_CONTEXT",
                score: score, followUp: followUp, target: .sourceSelection)
            XCTAssertTrue(prompt.contains("# LilyPond"))
            XCTAssertTrue(prompt.contains(ScoreContract.notice))
            XCTAssertTrue(prompt.contains("SOURCE_CONTEXT"))
            XCTAssertTrue(prompt.contains("answer_user"))
            XCTAssertTrue(prompt.contains("old text guards"))
            XCTAssertTrue(prompt.contains("contract-checked"))
            XCTAssertTrue(prompt.contains("Separate selections"))
            XCTAssertFalse(prompt.contains("# Graphic notation in Pondside"))
        }
    }

    func testSourceAgentToolsRejectAContractBreakingFixBeforeWriting() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-source-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("score.ly")
        let original = "\\version \"2.24.3\"\n\\score { \\new Staff { c'1 } }\n"
        let files = [StructuralEditing.File(id: root.path, tree: SyntaxTree(original))]
        let changes = try StructuralEditing.migrate(files, root: root.path, sharedBreaks: true)
        let managed = changes.flatMap(\.edits).apply(to: original)
        try managed.write(to: root, atomically: true, encoding: .utf8)
        let server = MCPServer(project: folder, role: .graphics)
        let tools = MCPServer.tools(for: .graphics).map(\.name)
        for tool in ["edit", "check", "render", "answer_user"] { XCTAssertTrue(tools.contains(tool)) }
        do {
            _ = try await server.edit([
                "file": .string(root.path), "root": .string(root.path),
                "edits": [["old": "c'1", "new": "\\time 3/4 c'1"]],
            ])
            XCTFail("A local meter in a managed measure must be refused")
        } catch {
            XCTAssertEqual(try String(contentsOf: root, encoding: .utf8), managed)
        }
    }
}

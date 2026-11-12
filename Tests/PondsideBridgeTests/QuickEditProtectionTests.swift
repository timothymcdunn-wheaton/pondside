import Foundation
import XCTest
import PondsideCore
import PondsideEngrave
@testable import PondsideBridge

final class QuickEditProtectionTests: XCTestCase {
    func testEveryAgentHunkNeedsOldTextOrMatchingRevision() throws {
        let text = "first\nsecond\n"
        XCTAssertThrowsError(try FileEdit.guarded([.init(new: "replace", fromLine: 2)], to: text))
        XCTAssertThrowsError(try FileEdit.guarded([.init(old: "first", new: "A", fromLine: 1), .init(new: "B", fromLine: 2)], to: text))
        let accepted = try FileEdit.guarded([.init(new: "replace", fromLine: 2)], to: text, revision: ContentHash(text).description)
        XCTAssertEqual(accepted.text, "first\nreplace\n")
        XCTAssertThrowsError(try FileEdit.guarded([.init(new: "replace", fromLine: 2)], to: "first\nuser edit\n", revision: ContentHash(text).description))
    }

    func testLineGuardsIncludeWhitespaceAndEmptyLines() throws {
        XCTAssertThrowsError(try FileEdit.guarded([.init(old: "", new: "replacement", fromLine: 1)], to: "user edit\n"))
        XCTAssertThrowsError(try FileEdit.guarded([.init(old: "  note", new: "replacement", fromLine: 1)], to: "    note\n"))
        let accepted = try FileEdit.guarded([.init(old: "1|   note", new: "  other", fromLine: 1)], to: "  note\n")
        XCTAssertEqual(accepted.text, "  other\n")
        let empty = try FileEdit.guarded([.init(old: "", new: "new", fromLine: 1)], to: "\n")
        XCTAssertEqual(empty.text, "new\n")
    }

    func testScoreContextReturnsTheRevisionForPositionalEdits() {
        let text = "{ c'4 d'4 }"
        let context = ScoreContext.describe(text: text, file: "score.ly", line: 1, character: 2, includeGraphic: false)
        XCTAssertEqual(context["revision"]?.string, ContentHash(text).description)
    }

    func testAppRejectionNeverFallsBackToDisk() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-edit-test-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("test.scd")
        try Data("old".utf8).write(to: source)
        let socket = "/tmp/pondside-edit-\(UUID().uuidString.prefix(8)).sock"
        let root = dir.appendingPathComponent("score.ly")
        let app = RPCSocketServer(path: socket) { method, _ in
            if method == "app.documents" { return [["root": .string(root.path), "files": []]] }
            throw RPCSocketServer.MethodError("The file has unsaved edits in Pondside")
        }
        try app.start()
        defer { app.stop() }
        let mcp = MCPServer(project: dir, appSocketPath: socket)
        let request: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "edit", "arguments": [
            "file": "test.scd", "edits": [["old": "old", "new": "agent"]],
        ]]]
        let reply = await mcp.handle(line: request.jsonString())
        let result = try JSONDecoder().decode(JSONValue.self, from: Data(try XCTUnwrap(reply).utf8))
        XCTAssertEqual(result["result"]?["isError"], true)
        XCTAssertTrue(result.jsonString().contains("unsaved edits"))
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "old")
    }

    func testAcceptedAppEditReceivesOriginalRevision() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-edit-test-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("test.scd")
        try Data("old".utf8).write(to: source)
        let socket = "/tmp/pondside-edit-\(UUID().uuidString.prefix(8)).sock"
        let root = dir.appendingPathComponent("score.ly")
        let app = RPCSocketServer(path: socket) { method, params in
            if method == "app.documents" { return [["root": .string(root.path), "files": []]] }
            guard method == "document.applyEdit", params["expected"]?[source.path]?.string == ContentHash("old").description,
                  params["replacements"]?[source.path]?.string == "agent" else {
                throw RPCSocketServer.MethodError("missing original snapshot")
            }
            try FileRevisionGuard.write("agent", to: source, expected: ContentHash("old"))
            return ["applied": true]
        }
        try app.start()
        defer { app.stop() }
        let mcp = MCPServer(project: dir, appSocketPath: socket)
        _ = try await mcp.callTool("edit", ["file": "test.scd", "edits": [["old": "old", "new": "agent"]]])
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "agent")
    }
}

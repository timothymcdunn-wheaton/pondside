import Foundation
import XCTest
import PondsideEngrave
@testable import PondsideBridge

final class MCPHistoryTests: XCTestCase {
    private func tool(_ server: MCPServer, _ name: String, _ arguments: JSONValue) async throws -> JSONValue {
        let request: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                  "params": ["name": .string(name), "arguments": arguments]]
        let reply = await server.handle(line: request.jsonString())
        let response = try JSONDecoder().decode(JSONValue.self, from: Data(try XCTUnwrap(reply).utf8))
        XCTAssertEqual(response["result"]?["isError"], false, response.jsonString())
        let text = try XCTUnwrap(response["result"]?["content"]?.array?.first?["text"]?.string)
        return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    func testBothAgentsCanInspectHistoryWithoutChangingProjectOrUserGit() async throws {
        guard let git = ShadowHistory.findGit() else { throw XCTSkip("git not installed") }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-mcp-history-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project"), store = base.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let score = project.appendingPathComponent("score.ly"), part = project.appendingPathComponent("part.ily")
        try "{ c'1 }\n".write(to: score, atomically: true, encoding: .utf8)
        try "part = { c'1 }\n".write(to: part, atomically: true, encoding: .utf8)
        func userGit(_ args: [String]) throws -> String {
            let out = try ProcessRunner.runBlocking(git, ["-C", project.path] + args)
            XCTAssertEqual(out.status, 0, out.stderrString)
            return out.stdoutString
        }
        _ = try userGit(["init", "--quiet"])
        _ = try userGit(["add", "score.ly", "part.ily"])
        _ = try userGit(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "--quiet", "-m", "user baseline"])
        let patch = project.appendingPathComponent("patch/score.scd")
        try FileManager.default.createDirectory(at: patch.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "~cue = ();\n".write(to: patch, atomically: true, encoding: .utf8)
        let history = ShadowHistory(score: score, root: store, git: git)
        try await history.checkpointProject(message: "first")
        try "{ d'1 }\n".write(to: score, atomically: true, encoding: .utf8)
        try await history.checkpointProject(message: "second")
        let checkpoints = try await history.checkpoints()
        let old = try XCTUnwrap(checkpoints.last?.revision), newer = try XCTUnwrap(checkpoints.first?.revision)
        try "{ e'1 }\n".write(to: score, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: part)
        let head = try userGit(["rev-parse", "HEAD"])
        let status = try userGit(["status", "--porcelain"])
        let index = try Data(contentsOf: project.appendingPathComponent(".git/index"))

        for role in [MCPServer.Role.graphics, .patch] {
            let server = MCPServer(project: project, role: role, historyRoot: store)
            let tools = await server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            for name in ["history_list", "history_read", "history_diff"] {
                XCTAssertTrue(tools?.contains(name) == true)
            }
            let list = try await tool(server, "history_list", ["file": "score.ly"])
            XCTAssertEqual(list["checkpoints"]?.array?.count, 2)
            XCTAssertEqual(list["checkpoints"]?.array?.first?["message"], "second")
            let files = try await tool(server, "history_read", ["file": "score.ly", "revision": .string(old)])
            XCTAssertEqual(files["files"], ["part.ily", "patch/score.scd", "score.ly"])
            let patchText = try await tool(server, "history_read", ["file": "score.ly", "revision": .string(old), "path": "patch/score.scd"])
            XCTAssertEqual(patchText["text"], "~cue = ();\n")
            let text = try await tool(server, "history_read", ["file": "score.ly", "revision": .string(old), "path": "part.ily"])
            XCTAssertEqual(text["text"], "part = { c'1 }\n")
            let diff = try await tool(server, "history_diff", ["file": "score.ly", "from": .string(old), "to": .string(newer)])
            XCTAssertTrue(diff["diff"]?.string?.contains("+{ d'1 }") == true)
            let disk = try await tool(server, "history_diff", ["file": "score.ly", "from": .string(newer), "path": "score.ly"])
            XCTAssertTrue(disk["diff"]?.string?.contains("+{ e'1 }") == true)
            XCTAssertFalse(disk["diff"]?.string?.contains("part.ily") == true)
        }
        XCTAssertEqual(try String(contentsOf: score, encoding: .utf8), "{ e'1 }\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path))
        XCTAssertEqual(try userGit(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try userGit(["status", "--porcelain"]), status)
        XCTAssertEqual(try Data(contentsOf: project.appendingPathComponent(".git/index")), index)
        let after = try await history.checkpoints()
        XCTAssertEqual(after, checkpoints)
    }

    func testEmptyHistoryAndInvalidPathsOrRevisions() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-mcp-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let score = base.appendingPathComponent("score.ly"), store = base.appendingPathComponent("history")
        try "{ c'1 }\n".write(to: score, atomically: true, encoding: .utf8)
        let server = MCPServer(project: base, historyRoot: store)
        let empty = try await tool(server, "history_list", ["file": "score.ly"])
        XCTAssertEqual(empty["checkpoints"], [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.path))
        try await ShadowHistory(score: score, root: store).checkpoint([score])
        for (name, arguments): (String, JSONValue) in [
            ("history_read", ["file": "score.ly", "revision": "HEAD", "path": "../outside.ly"]),
            ("history_read", ["file": "score.ly", "revision": "HEAD", "path": "/outside.ly"]),
            ("history_read", ["file": "score.ly", "revision": "--output=outside"]),
            ("history_diff", ["file": "score.ly", "from": "missing-revision"]),
            ("history_list", ["file": "score.ly", "limit": 0]),
        ] {
            let request: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": .string(name), "arguments": arguments]]
            let reply = await server.handle(line: request.jsonString())
            let response = try JSONDecoder().decode(JSONValue.self, from: Data(try XCTUnwrap(reply).utf8))
            XCTAssertEqual(response["result"]?["isError"], true, response.jsonString())
        }
    }
}

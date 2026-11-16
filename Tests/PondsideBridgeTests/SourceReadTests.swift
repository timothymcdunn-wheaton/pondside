import Foundation
import XCTest
@testable import PondsideBridge

final class SourceReadTests: XCTestCase {
    private func refuses(_ operation: () async throws -> JSONValue) async {
        do { _ = try await operation(); XCTFail("Expected refusal") } catch {}
    }

    func testIncludeGraphExactSourcePaginationAndScope() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("source-read-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "\\include \"voice.ily\"\n\\include \"missing.ily\"\n".write(to: dir.appendingPathComponent("score.ly"), atomically: true, encoding: .utf8)
        let source = (1...503).map { "é voice \($0)\r\n" }.joined()
        try source.write(to: dir.appendingPathComponent("voice.ily"), atomically: true, encoding: .utf8)
        try "private".write(to: dir.appendingPathComponent("unrelated.ily"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("alias.ily"), withDestinationURL: dir.appendingPathComponent("unrelated.ily"))
        let server = MCPServer(project: dir, role: .graphics)
        let index = try await server.readSource(["root": "score.ly"])
        XCTAssertEqual(index["files"]?.array?.count, 2)
        XCTAssertEqual(index["unresolved"]?.array, ["missing.ily"])
        var read = "", next = 1, pages = 0
        repeat {
            let page = try await server.readSource(["root": "score.ly", "file": "voice.ily", "from_line": .number(Double(next))])
            read += page["text"]!.string!
            XCTAssertTrue(page["numbered"]!.string!.hasPrefix("\(next)| "))
            pages += 1
            guard let following = page["next_line"]?.int else { break }
            next = following
        } while true
        XCTAssertEqual(pages, 3)
        XCTAssertEqual(read, source)
        for file in ["unrelated.ily", "alias.ily"] {
            await refuses { try await server.readSource(["root": "score.ly", "file": .string(file)]) }
        }
        for range: (Int, Int) in [(0, 1), (3, 2), (1, 501), (1, 999), (999, 999)] {
            await refuses { try await server.readSource(["root": "score.ly", "file": "voice.ily",
                "from_line": .number(Double(range.0)), "to_line": .number(Double(range.1))]) }
        }
        await refuses { try await MCPServer(project: dir, role: .patch).readSource(["root": "score.ly"]) }
        XCTAssertTrue(MCPServer.tools(for: .graphics).contains { $0.name == "read_source" })
        XCTAssertFalse(MCPServer.tools(for: .patch).contains { $0.name == "read_source" })
        let response = await server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"read_source","arguments":{"root":"score.ly","file":"voice.ily","from_line":501,"to_line":504}}}"#)
        XCTAssertTrue(response?.contains("next_line") == true)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("voice.ily"), encoding: .utf8), source)
    }
}

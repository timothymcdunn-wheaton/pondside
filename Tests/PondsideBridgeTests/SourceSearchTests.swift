import Foundation
import XCTest
@testable import PondsideBridge

final class SourceSearchTests: XCTestCase {
    private func refuses(_ operation: () throws -> JSONValue) {
        XCTAssertThrowsError(try operation())
    }

    func testSearchAndReadProjectFilesForBothRoles() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("source-search-\(UUID().uuidString)")
        let dir = base.appendingPathComponent("piece")
        try fm.createDirectory(at: dir.appendingPathComponent("patch/dependencies"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("renders"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        func write(_ text: String, _ path: String, in folder: URL? = nil) throws {
            try text.write(to: (folder ?? dir).appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        try write("\\include \"voice.ily\"\n", "score.ly")
        try write("flute = { c'4 }\n", "voice.ily")
        try write("SynthDef(\\fluteIn, { |gain = 1|\r\n  var sig = SoundIn.ar(0) * gain.lag(0.1);\r\n  Out.ar(0, sig);\r\n}).add;\r\n", "patch/score.scd")
        try write("~gainBus = Bus.control(s);\n", "patch/dependencies/buses.scd")
        try write("SynthDef(\\fluteIn) cached\n", "renders/old.scd")
        try write("SynthDef(\\fluteIn) in git\n", ".git/HEAD.scd")
        try write("TOKEN=SynthDef", ".env")
        try Data([0x53, 0x79, 0x6e, 0x00, 0x01]).write(to: dir.appendingPathComponent("blob.scd"))
        try write("SynthDef(\\secret)\n", "outside.scd", in: base)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("link.scd"), withDestinationURL: base.appendingPathComponent("outside.scd"))

        for role in [MCPServer.Role.graphics, .patch] {
            let names = MCPServer.tools(for: role).map(\.name)
            XCTAssertTrue(names.contains("search_files"), "\(role)")
            XCTAssertTrue(names.contains("read_file"), "\(role)")
        }
        let server = MCPServer(project: dir, role: .patch)

        let found = try server.searchFiles(["pattern": "SynthDef(\\fluteIn", "context": 1])
        let matches = try XCTUnwrap(found["matches"]?.array)
        XCTAssertEqual(matches.map { $0["file"]?.string }, ["patch/score.scd"])
        XCTAssertEqual(matches.first?["line"]?.int, 1)
        XCTAssertEqual(matches.first?["text"]?.string, "SynthDef(\\fluteIn, { |gain = 1|")
        XCTAssertEqual(matches.first?["after"]?.array, ["2|   var sig = SoundIn.ar(0) * gain.lag(0.1);"])

        let regex = try server.searchFiles(["pattern": "gain\\w*", "regex": true, "ignore_case": true, "extensions": [".scd"]])
        XCTAssertEqual(Set(regex["matches"]?.array?.compactMap { $0["file"]?.string } ?? []),
                       ["patch/score.scd", "patch/dependencies/buses.scd"])
        let scoped = try server.searchFiles(["pattern": "flute", "path": "voice.ily"])
        XCTAssertEqual(scoped["matches"]?.array?.count, 1)
        let capped = try server.searchFiles(["pattern": "a", "max_results": 1])
        XCTAssertEqual(capped["truncated"], true)
        XCTAssertEqual(try server.searchFiles(["pattern": "secret"])["matches"]?.array, [])
        XCTAssertEqual(try server.searchFiles(["pattern": "TOKEN"])["matches"]?.array, [])
        refuses { try server.searchFiles(["pattern": "(", "regex": true]) }
        refuses { try server.searchFiles(["pattern": "x", "path": "../outside.scd"]) }
        refuses { try server.searchFiles([:]) }

        let listing = try server.readFile([:])
        XCTAssertEqual(listing["files"]?.array?.compactMap { $0["file"]?.string },
                       ["patch/dependencies/buses.scd", "patch/score.scd", "score.ly", "voice.ily"])
        let read = try server.readFile(["file": "patch/score.scd", "from_line": 2, "to_line": 3])
        XCTAssertEqual(read["text"]?.string, "  var sig = SoundIn.ar(0) * gain.lag(0.1);\r\n  Out.ar(0, sig);\r\n")
        XCTAssertEqual(read["next_line"]?.int, 4)
        for bad: JSONValue in [["file": "../outside.scd"], ["file": base.appendingPathComponent("outside.scd").path],
                               ["file": "link.scd"], ["file": "blob.scd"], ["file": ".env"],
                               ["file": "score.ly", "from_line": 9], ["file": "score.ly", "from_line": 1, "to_line": 600]] {
            refuses { try server.readFile(bad) }
        }
        let response = await server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_files","arguments":{"pattern":"gain.lag"}}}"#)
        XCTAssertTrue(response?.contains("patch/score.scd") == true)
    }
}

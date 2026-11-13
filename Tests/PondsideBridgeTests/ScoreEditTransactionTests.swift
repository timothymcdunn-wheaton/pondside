import Foundation
import XCTest
import PondsideCore
import PondsideEngrave
@testable import PondsideBridge

final class ScoreEditTransactionTests: XCTestCase {
    private func refuses(_ operation: () async throws -> Void) async {
        do { try await operation(); XCTFail("Expected edit refusal") } catch {}
    }

    private func fixture() throws -> (URL, [StructuralEditing.File]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-edit-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("score.ly").path
        let files = [
            StructuralEditing.File(id: root, tree: SyntaxTree("\\version \"2.24.3\"\n\\include \"part.ily\"\n\\score { << \\new Staff \\flute \\new Staff \\electronics >> }")),
            StructuralEditing.File(id: dir.appendingPathComponent("part.ily").path,
                                   tree: SyntaxTree("flute = { c'1 }\nelectronics = { s1 }"))
        ]
        let changes = try StructuralEditing.migrate(files, root: root, sharedBreaks: true)
        let managed = files.map { file in
            StructuralEditing.File(id: file.id, tree: SyntaxTree(
                changes.filter { $0.file == file.id }.flatMap(\.edits).apply(to: file.tree.text)))
        }
        for file in managed { try file.tree.text.write(toFile: file.id, atomically: true, encoding: .utf8) }
        return (dir, managed)
    }

    private func request(_ files: [StructuralEditing.File], _ changes: [StructuralEditing.Change]) -> JSONValue {
        ["root": .string(files[0].id), "files": .array(changes.map { change in
            let original = files.first { $0.id == change.file }!.tree.text
            return ["file": .string(change.file),
                    "edits": [["old": .string(original), "new": .string(change.edits.apply(to: original))]]]
        })]
    }

    func testTwoNewMeasuresCommitAcrossAllVoices() async throws {
        let (dir, files) = try fixture()
        let changes = try StructuralEditing.insertMeasures(after: "pondsideBarA", count: 2,
            time: .common, files: files, root: files[0].id)
        let server = MCPServer(project: dir, role: .graphics)
        // Either half alone is rejected without touching disk.
        for change in changes {
            await refuses { _ = try await server.prepareScoreEdits(self.request(files, [change])) }
        }
        let plan = try await server.prepareScoreEdits(request(files, changes))
        for file in files { XCTAssertEqual(try String(contentsOfFile: file.id, encoding: .utf8), file.tree.text) }
        try ProjectSourceTransaction.replace(expected: plan.revisions, replacements: plan.replacements)
        let root = SyntaxTree(try String(contentsOfFile: files[0].id, encoding: .utf8))
        let part = SyntaxTree(try String(contentsOfFile: files[1].id, encoding: .utf8))
        XCTAssertEqual(StructuralEditing.names(in: root).count, 3)
        XCTAssertEqual(StructuralEditing.measures(in: part).count, 6)
    }

    func testBarSplitRequiresSharedDefinitionsAndEveryVoiceTogether() async throws {
        let (dir, files) = try fixture()
        let proposed = files.map { file in
            var edits: [TextEdit] = []
            for measure in StructuralEditing.measures(in: file.tree) {
                let pitched = file.tree.string(measure.body).contains("c'1")
                edits.append(TextEdit(measure.body, pitched ? " c'2~ " : " s1*0 "))
                edits.append(.insert(pitched
                    ? #" | \pondsideMeasure \pondsideBarB { c'2 }"#
                    : #" | \pondsideMeasure \pondsideBarB { s1*0 }"#,
                    at: measure.invocation.upperBound))
            }
            let text = edits.apply(to: file.tree.text).replacingOccurrences(
                of: #"pondsideBarA = { \time 4/4 s1*4/4 }"#,
                with: #"pondsideBarA = { \time 2/4 s1*2/4 }"# + "\n" + #"pondsideBarB = { \time 2/4 s1*2/4 }"#)
            return StructuralEditing.File(id: file.id, tree: SyntaxTree(text))
        }
        let changes = proposed.map { file in StructuralEditing.Change(file: file.id,
            edits: [TextEdit(0..<files.first { $0.id == file.id }!.tree.text.utf8.count, file.tree.text)]) }
        let server = MCPServer(project: dir, role: .graphics)
        for change in changes {
            await refuses { _ = try await server.prepareScoreEdits(self.request(files, [change])) }
        }
        let plan = try await server.prepareScoreEdits(request(files, changes))
        try ProjectSourceTransaction.replace(expected: plan.revisions, replacements: plan.replacements)
        let root = SyntaxTree(try String(contentsOfFile: files[0].id, encoding: .utf8))
        let voices = SyntaxTree(try String(contentsOfFile: files[1].id, encoding: .utf8))
        XCTAssertEqual(StructuralEditing.names(in: root), ["pondsideBarA", "pondsideBarB"])
        XCTAssertEqual(StructuralEditing.time(in: root, name: "pondsideBarA"), .init(beats: 2, beatType: 4))
        XCTAssertEqual(StructuralEditing.measures(in: voices).map(\.name),
                       ["pondsideBarA", "pondsideBarB", "pondsideBarA", "pondsideBarB"])
    }

    func testLaterBadGuardAndConcurrentVoiceChangeLeaveFilesUntouched() async throws {
        let (dir, files) = try fixture()
        let changes = try StructuralEditing.insertMeasures(after: "pondsideBarA", count: 2,
            time: .common, files: files, root: files[0].id)
        let server = MCPServer(project: dir, role: .graphics)
        let valid = request(files, changes)
        var entries = valid["files"]!.array!
        entries[entries.count - 1] = ["file": "part.ily", "edits": [["old": "not present", "new": "x"]]]
        await refuses { _ = try await server.prepareScoreEdits(["root": .string(files[0].id), "files": .array(entries)]) }
        for file in files { XCTAssertEqual(try String(contentsOfFile: file.id, encoding: .utf8), file.tree.text) }

        let plan = try await server.prepareScoreEdits(valid)
        let external = files[1].tree.text + "\n% external edit\n"
        try external.write(toFile: files[1].id, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ProjectSourceTransaction.replace(expected: plan.revisions, replacements: plan.replacements))
        XCTAssertEqual(try String(contentsOfFile: files[0].id, encoding: .utf8), files[0].tree.text)
        XCTAssertEqual(try String(contentsOfFile: files[1].id, encoding: .utf8), external)
    }

    func testWriteFailureRollsBackEarlierFile() async throws {
        let (dir, files) = try fixture()
        let changes = try StructuralEditing.insertMeasures(after: "pondsideBarA", count: 2,
            time: .common, files: files, root: files[0].id)
        let plan = try await MCPServer(project: dir, role: .graphics).prepareScoreEdits(request(files, changes))
        var writes = 0
        XCTAssertThrowsError(try ProjectSourceTransaction.replace(expected: plan.revisions, replacements: plan.replacements,
            write: { data, url in
                writes += 1
                if writes == 2 { throw CocoaError(.fileWriteNoPermission) }
                try data.write(to: url, options: .atomic)
            }))
        XCTAssertEqual(writes, 3)
        for file in files { XCTAssertEqual(try String(contentsOfFile: file.id, encoding: .utf8), file.tree.text) }
    }

    func testRoleScopeAndDiscovery() async throws {
        let (dir, files) = try fixture()
        let server = MCPServer(project: dir, role: .graphics)
        let response = await server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let listing = try JSONDecoder().decode(JSONValue.self, from: Data(response!.utf8))
        let tool = listing["result"]?["tools"]?.array?.first { $0["name"]?.string == "edit_files" }
        XCTAssertTrue(tool?["description"]?.string?.contains("pondside://contract") == true)
        XCTAssertEqual(tool?["inputSchema"]?["required"]?.array, ["root", "files"])
        let rejected = await server.handle(line: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"edit_files","arguments":{}}}"#)
        XCTAssertTrue(rejected?.contains("nonempty files") == true)
        XCTAssertTrue(MCPServer.tools(for: .graphics).contains { $0.name == "edit_files" })
        XCTAssertFalse(MCPServer.tools(for: .patch).contains { $0.name == "edit_files" })
        await refuses { _ = try await MCPServer(project: dir, role: .patch).prepareScoreEdits(
            ["root": .string(files[0].id), "files": []]) }
        await refuses { _ = try await MCPServer(project: dir).prepareScoreEdits(
            ["root": .string(files[0].id), "files": [["file": "outside.ily", "edits": [["old": "a", "new": "b"]]]]]) }
    }
}

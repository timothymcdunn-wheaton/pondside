import XCTest
import PondsideCore
@testable import PondsideEngrave

final class LensNotePreparationTests: XCTestCase {
    func testRepeatedPitchIntentionsUseLatestCollectionRevisionAndUndoExactly() async throws {
        let worker = LensNotePreparation()
        let original = "music = { \\collection { c' d' e' } s1 }"
        var tree = SyntaxTree(original)
        var inverses: [[TextEdit]] = []
        for _ in 0..<3 {
            let selected = tree.collections[0].events[1]
            let value = try await worker.prepare(.move(.step(1)), file: .init(id: "score", tree: tree),
                                                 structure: tree, files: [tree], ranges: [tree.events[selected].range])
            inverses.append(value.edit.edits.inverse(original: tree.bytes))
            XCTAssertEqual(value.tree.collections.count, 1)
            XCTAssertEqual(value.lens.selected.count, 1)
            tree = value.tree
        }
        XCTAssertEqual(tree.notes[tree.events[tree.collections[0].events[1]].notes[0]].absolute.step, 4)
        var text = tree.text
        for inverse in inverses.reversed() { text = inverse.apply(to: text) }
        XCTAssertEqual(text, original)
    }

    func testMeteredDurationStillRejectsOverflowWithoutChangingSource() async throws {
        let original = "\\score { \\new Staff { c'4 d'4 e'2 | f'1 } }"
        let changes = try StructuralEditing.migrate([.init(id: "score", tree: SyntaxTree(original))], root: "score", sharedBreaks: true)
        let tree = SyntaxTree(changes.flatMap(\.edits).apply(to: original))
        let event = try XCTUnwrap(tree.events.firstIndex { !$0.notes.isEmpty })
        do {
            _ = try await LensNotePreparation().prepare(.setDuration(DurationValue(text: "1")!), file: .init(id: "score", tree: tree),
                                                        structure: tree, files: [tree], ranges: [tree.events[event].range])
            XCTFail("A duration edit must not grow a metered bar")
        } catch { XCTAssertTrue(error is StructuralEditing.Overflow) }
        XCTAssertEqual(tree.reconstructed, tree.text)
    }
}

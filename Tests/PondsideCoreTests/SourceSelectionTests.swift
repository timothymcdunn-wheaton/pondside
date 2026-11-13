import XCTest
@testable import PondsideCore

final class SourceSelectionTests: XCTestCase {
    func testIndexedEventLookupMatchesOverlapAtEveryBoundary() {
        for text in ["{ c'4<e' g'>8r8 s4 q4 }", "{ \\grace { c'16 d' } e'4~ e'4 }", "\\lyricmode { one two -- three }"] {
            let tree = SyntaxTree(text)
            for lower in 0...tree.bytes.count {
                for upper in (lower + 1)...(tree.bytes.count + 1) {
                    let range = lower..<upper
                    XCTAssertEqual(tree.eventIndices(overlapping: range), tree.events.indices.filter { tree.events[$0].range.overlaps(range) })
                }
            }
        }
    }

    func testNoncontiguousNotesEditOnlyTheirTargets() throws {
        let tree = SyntaxTree("\\relative c' { c4 d e f g }")
        let ranges = [tree.events[0].range, tree.events[3].range]
        let selection = SourceSelection(ranges: ranges)
        XCTAssertEqual(selection.targets(in: tree).events, [0, 3])
        let edit = try XCTUnwrap(ScoreEditor(tree).move(events: selection.targets(in: tree).events, by: .octave(1)))
        let after = SyntaxTree(edit.edits.apply(to: tree.text))
        for i in tree.notes.indices {
            XCTAssertEqual(after.notes[i].absolute.diatonicIndex, tree.notes[i].absolute.diatonicIndex + ([1, 4].contains(i) ? 7 : 0))
        }
    }

    func testCommandClickAddsAndRemovesWithoutSelectingGaps() {
        let tree = SyntaxTree("{ c'4 d' e' f' }")
        let first = tree.events[0].range, last = tree.events[3].range
        let selected = SourceSelection(ranges: [first]).toggling(last, in: tree)
        XCTAssertEqual(selected.targets(in: tree).events, [0, 3])
        XCTAssertEqual(selected.toggling(first, in: tree).targets(in: tree).events, [3])
        XCTAssertTrue(selected.toggling(first, in: tree).toggling(last, in: tree).targets(in: tree).events.isEmpty)
    }

    func testDynamicMultiselectionDeletesOnlySelectedMarksAndUndoesExactly() throws {
        let tree = SyntaxTree("{ c'4\\p d'\\mf e'4-\\tweak color #red \\f f' }")
        let editor = ScoreEditor(tree)
        let marks = tree.events.flatMap { $0.postEvents }.compactMap { editor.mark(at: $0.lowerBound) }
            .filter { $0.kind == .dynamic }
        XCTAssertEqual(marks.count, 3)
        let selection = SourceSelection(ranges: [marks[0].range]).toggling(marks[2].range, in: tree)
        XCTAssertEqual(selection.ranges, [marks[0].range, marks[2].range])
        XCTAssertEqual(selection.toggling(marks[0].range, in: tree).ranges, [marks[2].range])
        let edit = try XCTUnwrap(editor.removeDynamics(at: selection.ranges.map(\.lowerBound)))
        let output = edit.edits.apply(to: tree.text)
        XCTAssertEqual(output, "{ c'4 d'\\mf e'4 f' }")
        XCTAssertEqual(edit.edits.inverse(original: tree.bytes).apply(to: output), tree.text)
        XCTAssertEqual(SyntaxTree(output).events.map(\.effectiveDuration), tree.events.map(\.effectiveDuration))
    }

    func testCommandClickRemovesANoteFromARange() {
        let tree = SyntaxTree("{ c'4 d' e' f' }")
        let selected = SourceSelection(ranges: [tree.events[0].range.lowerBound..<tree.events[3].range.upperBound])
        XCTAssertEqual(selected.toggling(tree.events[1].range, in: tree).targets(in: tree).events, [0, 2, 3])
    }

    func testMultipleChordMembersAndWholeEventsStayDistinct() {
        let tree = SyntaxTree("{ <c' e' g'>4 d' f' }")
        let selection = SourceSelection(ranges: [tree.notes[0].spelledRange, tree.notes[2].spelledRange, tree.events[2].range])
        XCTAssertEqual(selection.targets(in: tree).events, [2])
        XCTAssertEqual(selection.targets(in: tree).notes, [0, 2])
    }

    func testCueSelectionAndBulkDeletionPreserveTheUnselectedCue() throws {
        let tree = SyntaxTree("cues = { s4*0\\ecue \"1\" s4 s4*0\\ecue \"2\" s4 s4*0\\ecue \"3\" s2 }")
        let selection = SourceSelection(ranges: [tree.cues[0].command]).toggling(tree.cues[2].command, in: tree)
        XCTAssertEqual(tree.cues.filter { selection.ranges.contains($0.command) }.map(\.label), ["1", "3"])
        let edit = try XCTUnwrap(ScoreEditor(tree).deleteCues([tree.cues[0], tree.cues[2]]))
        let result = SyntaxTree(edit.edits.apply(to: tree.text))
        XCTAssertEqual(result.cues.map(\.label), ["2"])
        XCTAssertEqual(result.reconstructed, result.text)
        XCTAssertEqual(result.events.filter { $0.effectiveDuration.factorNumerator != 0 }.map(\.effectiveDuration),
                       tree.events.filter { $0.effectiveDuration.factorNumerator != 0 }.map(\.effectiveDuration))
    }

    func testLensKeepsOnlyExplicitlySelectedEvents() throws {
        let tree = SyntaxTree("{ c'4 d' e' f' | g'4 a' b' c'' }")
        let lens = try XCTUnwrap(LensScoreBuilder.build(tree: tree, selection: tree.events[0].range, selectedEvents: [0, 7]))
        XCTAssertEqual(lens.selected, [0, 7])
        XCTAssertTrue(lens.events.contains { $0.sourceEvent == 7 })
    }
    func testHistoryRestoresExactSourceAndRanges() throws {
        let original = SyntaxTree("{ c'4 d' e' f' }")
        let ranges = [original.events[0].range, original.events[3].range]
        let edit = try XCTUnwrap(ScoreEditor(original).move(events: [0, 3], by: .octave(1)))
        let current = SyntaxTree(edit.edits.apply(to: original.text))
        let restored = try UnmeteredInputPlan.prepare([
            .restore(texts: ["score.ly": original.text], selection: ranges[0], name: "Move", ranges: ranges)
        ], files: [.init(id: "score.ly", tree: current)], root: "score.ly", active: "score.ly", anchor: 0)
        XCTAssertEqual(restored.files[0].tree.text, original.text)
        XCTAssertEqual(restored.selectionRanges, ranges)
        XCTAssertEqual(SourceSelection(ranges: restored.selectionRanges ?? []).targets(in: restored.files[0].tree).events, [0, 3])
    }

    func testUnmeteredEditKeepsDiscontiguousSelection() throws {
        let original = SyntaxTree("{ c'4 d' e' f' }")
        let edit = try XCTUnwrap(ScoreEditor(original).move(events: [0, 3], by: .octave(1)))
        let result = try UnmeteredInputPlan.prepare([.content(edit, discontiguous: true)],
            files: [.init(id: "score.ly", tree: original)], root: "score.ly", active: "score.ly", anchor: 0)
        let ranges = try XCTUnwrap(result.selectionRanges)
        XCTAssertEqual(SourceSelection(ranges: ranges).targets(in: result.files[0].tree).events, [0, 3])
    }

}

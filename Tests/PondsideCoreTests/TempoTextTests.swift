import XCTest
@testable import PondsideCore

/// A typed metronome mark is always written as one, with or without spaces.
final class TempoTextTests: XCTestCase {
    func testMetronomeMarksWithAndWithoutSpaces() {
        XCTAssertEqual(TempoText.lilypond("4=120"), "4 = 120")
        XCTAssertEqual(TempoText.lilypond("4 = 120"), "4 = 120")
        XCTAssertEqual(TempoText.lilypond("Allegro 4=132"), "\"Allegro\" 4 = 132")
        XCTAssertEqual(TempoText.lilypond("Allegro4.=60"), "\"Allegro\" 4. = 60")
        XCTAssertEqual(TempoText.lilypond("q=96"), "4 = 96")
        XCTAssertEqual(TempoText.lilypond("♩ = 60"), "4 = 60")
        XCTAssertEqual(TempoText.lilypond("Lento e = 52"), "\"Lento\" 8 = 52")
        XCTAssertEqual(TempoText.lilypond("4=120–132"), "4 = 120-132")
    }

    func testWordsStayText() {
        XCTAssertEqual(TempoText.lilypond("Allegro"), "\"Allegro\"")
        XCTAssertEqual(TempoText.lilypond("Andante=60"), "\"Andante=60\"")
        XCTAssertEqual(TempoText.lilypond("Say \"hi\""), "\"Say \\\"hi\\\"\"")
    }

    // MARK: Selecting a tempo mark

    private let score = #"{ \tempo "Allegro" 4. = 60-72 c4 \tempo \markup \italic "x" d4 \tempo 4 = 120 | e4 }"#

    private func offsets(_ text: String) -> [Int] {
        let bytes = Array(text.utf8), word = Array("\\tempo".utf8)
        return bytes.indices.filter { Array(bytes[$0..<min(bytes.count, $0 + word.count)]) == word }
    }

    func testATempoMarkIsItsWholeCommand() {
        let tree = SyntaxTree(score)
        let marks = offsets(score).compactMap { ScoreEditor(tree).tempoMark(at: $0).map(tree.string) }
        XCTAssertEqual(marks, [#"\tempo "Allegro" 4. = 60-72"#, #"\tempo \markup \italic "x""#, #"\tempo 4 = 120"#])
    }

    func testHidingKeepsTheTempoAndShowingRestoresIt() throws {
        for offset in offsets(score) {
            let (edit, selection) = try XCTUnwrap(ScoreEditor(SyntaxTree(score)).toggleTempoHidden(at: offset))
            let hidden = edit.edits.apply(to: score)
            let tree = SyntaxTree(hidden)
            XCTAssertEqual(tree.reconstructed, hidden)
            XCTAssertTrue(tree.string(selection).hasPrefix("\\tempo"))
            XCTAssertTrue(ScoreEditor(tree).isTempoHidden(selection))
            let shown = try XCTUnwrap(ScoreEditor(tree).toggleTempoHidden(at: selection.lowerBound))
            XCTAssertEqual(shown.edit.edits.apply(to: hidden), score)
            // Deleting a hidden tempo takes its \omit with it.
            let deleted = try XCTUnwrap(ScoreEditor(tree).removeTempo(at: selection.lowerBound)).edits.apply(to: hidden)
            XCTAssertFalse(deleted.contains("MetronomeMark"))
            XCTAssertEqual(offsets(deleted).count, 2)
        }
    }

    func testTheClipboardHoldsOneTempoCommand() {
        XCTAssertEqual(ScoreEditor.tempoCommand(in: "\\tempo 4 = 120\n"), "\\tempo 4 = 120")
        XCTAssertNil(ScoreEditor.tempoCommand(in: "\\tempo 4 = 120 c4"))
        XCTAssertNil(ScoreEditor.tempoCommand(in: "c4 d4"))
    }

    func testCommaTogglesABreathMark() throws {
        var input = NoteInput()
        XCTAssertEqual(input.handle(KeyInput(.character(",")), now: 0), [.toggleBreath])
        let text = "{ c'4-. d'4 }"
        let tree = SyntaxTree(text)
        let added = try XCTUnwrap(ScoreEditor(tree).toggleBreath(after: 0)).edits.apply(to: text)
        XCTAssertEqual(added, "{ c'4-. \\tweak Y-offset 3 \\breathe d'4 }")
        let again = SyntaxTree(added)
        let removed = try XCTUnwrap(ScoreEditor(again).toggleBreath(after: 0))
        XCTAssertEqual(removed.edits.apply(to: added), text)
        // A plain mark, or one tweaked by hand, toggles off too.
        for mark in ["\\breathe", "\\tweak Y-offset #4.5 \\breathe"] {
            let marked = "{ c'4-. \(mark) d'4 }"
            let edit = try XCTUnwrap(ScoreEditor(SyntaxTree(marked)).toggleBreath(after: 0))
            XCTAssertEqual(edit.name, "Remove Breath Mark")
            XCTAssertEqual(edit.edits.apply(to: marked), text)
        }
    }
}

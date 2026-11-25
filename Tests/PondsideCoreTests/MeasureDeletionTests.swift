import XCTest
import PondsideCore

/// Delete Bar (⌥⌫, `StructuralEditing.deleteMeasures`) and ⌫ on a key
/// signature, breath mark, clef or graphic (`ScoreEditor` music commands).
final class MeasureDeletionTests: XCTestCase {
    private typealias SE = StructuralEditing

    private func file(_ id: String, _ text: String) -> SE.File { .init(id: id, tree: SyntaxTree(text)) }

    private func apply(_ changes: [SE.Change], to files: [SE.File]) -> [SE.File] {
        files.map { source in
            let edits = changes.filter { $0.file == source.id }.flatMap(\.edits)
            XCTAssertTrue(edits.isNonOverlapping)
            let text = edits.apply(to: source.tree.text)
            XCTAssertEqual(edits.inverse(original: source.tree.bytes).apply(to: text), source.tree.text)
            let result = file(source.id, text)
            XCTAssertEqual(result.tree.reconstructed, text)
            return result
        }
    }

    private func managed(_ part: String = "flute = \\relative c' { \\time 4/4 c4 d e f | g1 \\break | a1 }\nelectronics = { s1 | s1 | s1 }") throws -> [SE.File] {
        let files = [file("score.ly", "\\version \"2.24.3\"\n\\include \"part.ily\"\n\\score { << \\new Staff \\flute \\new Staff \\electronics >> }"),
                     file("part.ily", part)]
        return apply(try SE.migrate(files, root: "score.ly", sharedBreaks: true), to: files)
    }

    private func offset(of needle: String, in text: String) -> Int {
        let bytes = Array(text.utf8), pattern = Array(needle.utf8)
        for i in 0...(bytes.count - pattern.count) where Array(bytes[i..<(i + pattern.count)]) == pattern { return i }
        XCTFail("\(needle) not found")
        return 0
    }

    func testDeletingABarRemovesItEverywhereAndKeepsTheBreakBeforeTheNextBar() throws {
        let files = try managed()
        let after = apply(try SE.deleteMeasures(["pondsideBarB"], files: files, root: "score.ly"), to: files)
        try SE.validate(after, root: "score.ly")
        XCTAssertEqual(SE.names(in: after[0].tree), ["pondsideBarA", "pondsideBarC"])
        XCTAssertEqual(SE.measures(in: after[1].tree).map(\.name), ["pondsideBarA", "pondsideBarC", "pondsideBarA", "pondsideBarC"])
        XCTAssertFalse(after[1].tree.text.contains("g1"))
        // The break that ended bar B now ends bar A: C still starts a system.
        XCTAssertEqual(SE.breakBefore("pondsideBarC", in: after[0].tree), .system)
        // Bar C's a keeps its pitch in the \relative chain.
        let pitches = after[1].tree.notes.map(\.absolute)
        XCTAssertEqual(pitches.last, files[1].tree.notes.map(\.absolute).last)
    }

    func testDeletingTheFirstBarRespellsTheRelativeChain() throws {
        let files = try managed()
        let after = apply(try SE.deleteMeasures(["pondsideBarA"], files: files, root: "score.ly"), to: files)
        try SE.validate(after, root: "score.ly")
        XCTAssertTrue(after[1].tree.text.contains("g'1"), after[1].tree.text)
        XCTAssertEqual(Array(after[1].tree.notes.map(\.absolute).suffix(2)), Array(files[1].tree.notes.map(\.absolute).suffix(2)))
    }

    func testANoteInheritingItsDurationFromTheDeletedBarKeepsIt() throws {
        let files = try managed("flute = { c'4 c' c' c' | d'2 d' | e' e' }\nelectronics = { s1 | s1 | s1 }")
        let after = apply(try SE.deleteMeasures(["pondsideBarB"], files: files, root: "score.ly"), to: files)
        try SE.validate(after, root: "score.ly")
        XCTAssertEqual(after[1].tree.events.filter { !$0.notes.isEmpty }.last?.effectiveDuration.text, "2")
    }

    func testTheFinalBarlineMovesToTheNewLastBarOfItsOwnVoice() throws {
        let files = try managed("flute = { c'1 | d'1 \\bar \"|.\" }\nelectronics = { s1 | s1 }")
        let after = apply(try SE.deleteMeasures(["pondsideBarB"], files: files, root: "score.ly"), to: files)
        try SE.validate(after, root: "score.ly")
        let measures = SE.measures(in: after[1].tree)
        XCTAssertTrue(after[1].tree.string(measures[0].body).contains("c'1 \\bar \"|.\""))
        XCTAssertFalse(after[1].tree.string(measures[1].body).contains("\\bar"))
    }

    func testTheLastBarCannotBeDeleted() throws {
        let files = try managed("flute = { c'1 | d'1 }\nelectronics = { s1 | s1 }")
        XCTAssertThrowsError(try SE.deleteMeasures(["pondsideBarA", "pondsideBarB"], files: files, root: "score.ly"))
        XCTAssertThrowsError(try SE.deleteMeasures(["pondsideBarZ"], files: files, root: "score.ly"))
    }

    func testDeletingAnAddedBarRestoresTheSource() throws {
        let files = try managed()
        let added = apply(try SE.insertMeasures(after: "pondsideBarA", count: 1, time: .common, files: files, root: "score.ly"), to: files)
        let back = apply(try SE.deleteMeasures(["pondsideBarD"], files: added, root: "score.ly"), to: added)
        XCTAssertEqual(back[0].tree.text, files[0].tree.text)
        XCTAssertEqual(back[1].tree.text, files[1].tree.text)
    }

    func testBarsOnTheirOwnLinesTakeTheirLines() throws {
        let files = try managed("flute = {\n  c'1 |\n  d'1 |\n  e'1\n}\nelectronics = { s1 | s1 | s1 }")
        let after = apply(try SE.deleteMeasures(SE.names(from: "pondsideBarC", through: "pondsideBarB", in: files[0].tree),
                                                files: files, root: "score.ly"), to: files)
        try SE.validate(after, root: "score.ly")
        XCTAssertEqual(SE.names(in: after[0].tree), ["pondsideBarA"])
        XCTAssertFalse(after[1].tree.text.contains("\n \n"))
        XCTAssertFalse(after[1].tree.text.contains("d'1"))
    }

    func testAClefOrKeySetInADeletedBarCarriesIntoTheNextBar() throws {
        let files = try managed("flute = { \\clef bass \\key d \\major c1 | \\clef treble d''1 | e''1 | \\clef alto f'1 }\nelectronics = { s1 | s1 | s1 | s1 }")
        let after = apply(try SE.deleteMeasures(["pondsideBarA", "pondsideBarB"], files: files, root: "score.ly"), to: files)
        try SE.validate(after, root: "score.ly")
        let measures = SE.measures(in: after[1].tree)
        XCTAssertEqual(measures.first?.name, "pondsideBarC")
        let c = after[1].tree.string(measures[0].body)
        XCTAssertTrue(c.contains("\\clef treble"), c)
        XCTAssertTrue(c.contains("\\key d \\major"), c)
        XCTAssertFalse(c.contains("\\clef bass"), c)
        // A bar that sets its own clef keeps only its own.
        let own = apply(try SE.deleteMeasures(["pondsideBarC"], files: files, root: "score.ly"), to: files)
        let d = own[1].tree.string(SE.measures(in: own[1].tree)[2].body)
        XCTAssertEqual(d.components(separatedBy: "\\clef").count, 2, d)
    }

    func testBarNumberChecksAfterTheDeletedBarsRenumber() throws {
        let files = try managed("flute = { c'1 | d'1 | \\barNumberCheck #3 e'1 }\nelectronics = { s1 | s1 | s1 }")
        let after = apply(try SE.deleteMeasures(["pondsideBarA"], files: files, root: "score.ly"), to: files)
        XCTAssertTrue(after[1].tree.text.contains("\\barNumberCheck #2"), after[1].tree.text)
    }

    func testAGraphicCutInTwoByTheDeletedBarGoesWithIt() throws {
        // Make Score Pondside-Ready leaves graphics to LilyPond; added afterwards.
        var files = try managed("flute = { c'1 | d'1 | e'1 }\nelectronics = { s1 | s1 | s1 }")
        files[1] = file("part.ily", files[1].tree.text.replacingOccurrences(of: "c'1", with: "c'1\\startGraphic \"arrow\" #'()")
                                                     .replacingOccurrences(of: "e'1", with: "e'1\\stopGraphic"))
        // (The score defines no \\startGraphic here, so the contract check would refuse it.)
        let after = apply(try SE.deleteMeasures(["pondsideBarA"], files: files, root: "score.ly", validatingContract: false), to: files)
        XCTAssertFalse(after[1].tree.text.contains("\\stopGraphic"), after[1].tree.text)
        XCTAssertTrue(after[1].tree.text.contains("e'1"))
    }

    /// An evaluated layout voice keeps its skips, one per anchor; what
    /// happens in the deleted bar goes, and its anchors move to the barline.
    func testALayoutVoiceLosesTheDeletedBarsCuesGraphicsAndTempos() throws {
        let text = """
        % pondside-structure v1 evaluated=1
        pondsideBarA = { \\time 4/4 s1*4/4 }
        pondsideBarB = { \\time 3/4 s1*3/4 \\break }
        pondsideBarC = { \\time 3/4 s1*3/4 }
        pondsideTimeline = #(make-sequential-music (map (lambda (name) name) '(pondsideBarA pondsideBarB pondsideBarC)))
        % end pondside-structure
        tempoMark = #(define-music-function (bpm) (number?) #{ \\tempo 4 = #bpm #})
        fl = { \\pondsideMeasure \\pondsideBarA { c'1 } | \\pondsideMeasure \\pondsideBarB { d'2 e'4 } | \\pondsideMeasure \\pondsideBarC { f'2. } | }
        cues = {
          \\pondsideLayout #'(
            (SkipEvent 1/1 1/1 (pondsideBarA . 0) (pondsideBarA . 1))
            (SkipEvent 1/2 1/2 (pondsideBarB . 0/1) (pondsideBarB . 2/3))
            (SkipEvent 0/1 0/1 (pondsideBarB . 2/3) (pondsideBarB . 2/3))
            (SkipEvent 1/4 1/4 (pondsideBarB . 2/3) (pondsideBarB . 1))
            (SkipEvent 3/4 3/4 (pondsideBarC . 0/1) (pondsideBarC . 1))
          ) \\pondsideTimeline {
          \\tempoMark 60 s1 |
          \\tempoMark 90 s2 \\startWedges s4*0\\ecue "2" <>\\p\\< s4 \\stopGraphic |
          \\tempoMark 60 s2.\\ecue "3" |
          }
        }
        """
        let files = [file("score.ly", text)]
        let after = apply(try SE.deleteMeasures(["pondsideBarB"], files: files, root: "score.ly", validatingContract: false), to: files)
        let result = after[0].tree.text
        XCTAssertTrue(result.contains("(SkipEvent 1/2 1/2 (pondsideBarA . 1) (pondsideBarA . 1))"), result)
        XCTAssertTrue(result.contains("(SkipEvent 3/4 3/4 (pondsideBarC . 0/1) (pondsideBarC . 1))"), result)
        XCTAssertTrue(result.contains("'(pondsideBarA pondsideBarC)))"), result)
        XCTAssertTrue(result.contains("pondsideBarA = { \\time 4/4 s1*4/4 \\break }"), result)
        XCTAssertFalse(result.contains("\\ecue \"2\""), result)
        XCTAssertTrue(result.contains("\\ecue \"3\""), result)
        XCTAssertFalse(result.contains("\\startWedges"), result)
        XCTAssertFalse(result.contains("\\stopGraphic"), result)
        XCTAssertFalse(result.contains("\\p\\<"), result)
        XCTAssertFalse(result.contains("\\tempoMark 90"), result)
        XCTAssertTrue(result.contains("\\tempoMark 60 s2."), result)
        // The skips themselves stay: the anchors count them.
        XCTAssertTrue(result.contains("s2 s4*0"), result)
    }

    // MARK: Music commands

    func testKeySignaturesBreathMarksAndClefsAreDeletable() {
        let text = "{ \\key d \\major c'4 \\breathe d'4 \\clef \"treble_8\" e'4\n  \\clef bass\n  f4 }"
        let tree = SyntaxTree(text)
        let editor = ScoreEditor(tree)
        let key = editor.musicCommand(at: offset(of: "\\key", in: text))
        XCTAssertEqual(key.map { tree.string($0.range) }, "\\key d \\major")
        XCTAssertEqual(editor.removeMusicCommand(at: offset(of: "\\key", in: text))?.edits.apply(to: text),
                       "{ c'4 \\breathe d'4 \\clef \"treble_8\" e'4\n  \\clef bass\n  f4 }")
        XCTAssertEqual(editor.removeMusicCommand(at: offset(of: "\\breathe", in: text))?.edits.apply(to: text),
                       "{ \\key d \\major c'4 d'4 \\clef \"treble_8\" e'4\n  \\clef bass\n  f4 }")
        let e = tree.events.firstIndex { tree.string($0.range).hasPrefix("e'") }!
        let f = tree.events.firstIndex { tree.string($0.range).hasPrefix("f") }!
        XCTAssertEqual(editor.removeCommand("\\clef", before: e)?.edits.apply(to: text),
                       "{ \\key d \\major c'4 \\breathe d'4 e'4\n  \\clef bass\n  f4 }")
        // Alone on its line, the line goes.
        XCTAssertEqual(editor.removeCommand("\\clef", before: f)?.edits.apply(to: text),
                       "{ \\key d \\major c'4 \\breathe d'4 \\clef \"treble_8\" e'4\n  f4 }")
        XCTAssertNil(editor.removeCommand("\\clef", before: 0))
    }

    func testAGraphicIsDeletedWithItsStopAndNestedGraphicsPairUp() {
        let text = "{ c'4\\startGraphic \"box\" #'((label . \"x\")) d'4 e'4\\startRipples f'4\\stopGraphic g'4\\stopGraphic \\startTrillSpan a'4 }"
        let tree = SyntaxTree(text)
        let editor = ScoreEditor(tree)
        let box = editor.graphic(at: offset(of: "\\startGraphic", in: text) + 3)
        XCTAssertEqual(box.map { tree.string($0.start) }, "\\startGraphic \"box\" #'((label . \"x\"))")
        XCTAssertEqual(editor.removeGraphic(at: offset(of: "\\startGraphic", in: text))?.edits.apply(to: text),
                       "{ c'4 d'4 e'4\\startRipples f'4\\stopGraphic g'4 \\startTrillSpan a'4 }")
        XCTAssertEqual(editor.removeGraphic(at: offset(of: "\\startRipples", in: text))?.edits.apply(to: text),
                       "{ c'4\\startGraphic \"box\" #'((label . \"x\")) d'4 e'4 f'4 g'4\\stopGraphic \\startTrillSpan a'4 }")
        XCTAssertNil(editor.graphic(at: offset(of: "\\startTrillSpan", in: text)))
    }

    func testOptionDeleteIsDeleteBar() {
        var input = NoteInput()
        XCTAssertEqual(input.handle(KeyInput(.delete, shift: false, option: true, command: false, control: false), now: 0), [.run("edit.deleteBar")])
        XCTAssertEqual(input.handle(KeyInput(.delete, shift: false, option: false, command: false, control: false), now: 0), [.delete])
        XCTAssertTrue(Keymap().problems().isEmpty)
    }
}

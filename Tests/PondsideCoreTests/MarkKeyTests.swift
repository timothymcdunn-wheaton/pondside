import XCTest
@testable import PondsideCore

final class MarkKeyTests: XCTestCase {
    private func cycle(_ id: CommandID, _ text: String, events: [Int] = [0]) throws -> (String, Int?) {
        let mark = try XCTUnwrap(NotationMarks.mark(id))
        let tree = SyntaxTree(text)
        let result = try XCTUnwrap(ScoreEditor(tree).cycle(mark, events: events))
        let out = result.edit.edits.apply(to: text)
        XCTAssertEqual(SyntaxTree(out).reconstructed, out)
        return (out, result.variant)
    }

    func testFermataKeyCyclesThroughItsFamilyThenOff() throws {
        var text = "{ c'4 r4 }"
        var seen: [String] = []
        for _ in 0..<5 {
            let (out, _) = try cycle("add.fermata", text)
            seen.append(out)
            text = out
        }
        XCTAssertEqual(seen, ["{ c'4\\fermata r4 }", "{ c'4\\shortfermata r4 }", "{ c'4\\longfermata r4 }",
                              "{ c'4\\verylongfermata r4 }", "{ c'4 r4 }"])
        // Rests take fermatas too.
        XCTAssertEqual(try cycle("add.fermata", "{ c'4 r4 }", events: [1]).0, "{ c'4 r4\\fermata }")
    }

    func testEverySelectedNoteGetsTheFirstNotesNextVariant() throws {
        let (out, variant) = try cycle("add.staccato", "{ c'4-. d'4 e'4-! }", events: [0, 1, 2])
        XCTAssertEqual(out, "{ c'4-! d'4-! e'4-! }")
        XCTAssertEqual(variant, 1)
        XCTAssertEqual(try cycle("add.staccato", out, events: [0, 1, 2]).0, "{ c'4 d'4 e'4 }")
        // Staccato marks don't go on rests.
        XCTAssertNil(ScoreEditor(SyntaxTree("{ r4 }")).cycle(NotationMarks.mark("add.staccato")!, events: [0]))
    }

    func testTremoloStrokesFollowTheNoteValue() throws {
        var text = "{ c'4 }"
        var seen: [String] = []
        for _ in 0..<4 {
            text = try cycle("add.tremolo", text).0
            seen.append(text)
        }
        XCTAssertEqual(seen, ["{ c'4:32 }", "{ c'4:16 }", "{ c'4:8 }", "{ c'4 }"])
        XCTAssertEqual(try cycle("add.tremolo", "{ c'8 }").0, "{ c'8:64 }")
        XCTAssertEqual(try cycle("add.tremolo", "{ c'4. d' }", events: [1]).0, "{ c'4. d':32 }")
    }

    func testNoteheadKeyCyclesThroughContemporaryHeadsThenNormal() throws {
        var text = "{ c'4 d'4 }"
        var styles: [String] = []
        for _ in 0..<NotationMarks.noteheads.count {
            text = try cycle("add.notehead", text).0
            styles.append(text)
        }
        XCTAssertEqual(styles.first, "{ \\tweak NoteHead.style #'cross c'4 d'4 }")
        XCTAssertEqual(styles[5], "{ \\tweak NoteHead.style #'do \\tweak NoteHead.rotation #'(180 0 0) c'4 d'4 }")
        XCTAssertEqual(styles.last, "{ \\tweak NoteHead.style #'la c'4 d'4 }")
        let (normal, variant) = try cycle("add.notehead", text)
        XCTAssertEqual(normal, "{ c'4 d'4 }")
        XCTAssertNil(variant)
        // Every member of a chord, and a style typed by hand is replaced.
        XCTAssertEqual(try cycle("add.notehead", "{ <c' e'>2 \\tweak NoteHead.style #'diamond g'4 }", events: [0, 1]).0,
                       "{ <\\tweak NoteHead.style #'cross c' \\tweak NoteHead.style #'cross e'>2 \\tweak NoteHead.style #'cross g'4 }")
        // The tweak leaves relative octaves alone, and rests take no head.
        let tree = SyntaxTree("\\relative { c'4 \\tweak NoteHead.style #'cross g'4 }")
        XCTAssertEqual(tree.notes.last?.absolute.octave, SyntaxTree("\\relative { c'4 g'4 }").notes.last?.absolute.octave)
        XCTAssertNil(ScoreEditor(SyntaxTree("{ r4 }")).cycle(NotationMarks.mark("add.notehead")!, events: [0]))
    }

    func testNoteheadsReachTheLens() throws {
        let text = "{ \\tweak NoteHead.style #'cross c'4 <c' \\tweak NoteHead.style #'harmonic f'>4 \\tweak NoteHead.style #'do \\tweak NoteHead.rotation #'(180 0 0) d'2 }"
        let xml = try XCTUnwrap(LensScoreBuilder.build(tree: SyntaxTree(text), selection: 32..<33)).xml
        XCTAssertTrue(xml.contains("<notehead>x</notehead>"), xml)
        XCTAssertTrue(xml.contains("<notehead filled=\"no\">diamond</notehead>"), xml)
        XCTAssertTrue(xml.contains("<notehead>inverted triangle</notehead>"), xml)
        let mark = try XCTUnwrap(NotationMarks.mark("add.notehead"))
        XCTAssertEqual(mark.ghost(4, durationLog: 1)?.glyph, "\u{E0BD}", "a half note's triangle is hollow")
        XCTAssertEqual(mark.ghost(nil, durationLog: 2)?.placement, .head)
    }

    func testCaesuraAndSyncLineToggle() throws {
        let (added, _) = try cycle("add.caesura", "{ c'4 d'4 }")
        XCTAssertEqual(added, "{ c'4 \\caesura d'4 }")
        XCTAssertEqual(try cycle("add.caesura", added).0, "{ c'4 d'4 }")

        let text = "{ c'4 d'4 }"
        let sync = try XCTUnwrap(ScoreEditor(SyntaxTree(text)).toggleSyncLine(before: 1)).edits.apply(to: text)
        XCTAssertEqual(sync, "{ c'4 \\bar \";\" d'4 }")
        let tree = SyntaxTree(sync)
        let back = try XCTUnwrap(ScoreEditor(tree).toggleSyncLine(before: try XCTUnwrap(tree.events.indices.last)))
        XCTAssertEqual(back.edits.apply(to: sync), text)
    }

    func testMarkAndScoreKeysReachTheirCommands() {
        var input = NoteInput()
        XCTAssertEqual(input.handle(KeyInput(.character("'")), now: 0), [.mark("add.staccato")])
        XCTAssertEqual(input.handle(KeyInput(.character("u")), now: 0), [.mark("add.fermata")])
        XCTAssertEqual(input.handle(KeyInput(.character("/")), now: 0), [.mark("add.caesura")])
        XCTAssertEqual(input.handle(KeyInput(.character("t")), now: 0), [.run("add.tuplet")])
        XCTAssertEqual(input.handle(KeyInput(.character("C")), now: 0), [.run("add.clef")])
        XCTAssertEqual(input.handle(KeyInput(.character("B")), now: 0), [.run("add.box")])
        XCTAssertEqual(input.handle(KeyInput(.left, command: true), now: 0), [.run("go.first")])
        XCTAssertEqual(input.handle(KeyInput(.right, command: true), now: 0), [.run("go.last")])
        // Note letters stay notes, and \ still starts an expression.
        XCTAssertEqual(input.handle(KeyInput(.character("c")), now: 0), [.insertNote(step: 0)])
        XCTAssertEqual(input.handle(KeyInput(.character("\\")), now: 0), [.buffer("\\")])
        XCTAssertEqual(input.handle(KeyInput(.character("u")), now: 0), [.buffer("\\u")])
    }

    /// Menus and hints show what the score keys really do.
    func testCatalogShowsEveryScoreKey() {
        let keymap = Keymap()
        for (c, id) in ScoreKeys.commands {
            XCTAssertEqual(keymap.commands[id]?.keys.contains(ScoreKeys.label(c)), true, "\(id) should list \(ScoreKeys.label(c))")
        }
        for m in NotationMarks.all {
            XCTAssertEqual(keymap.commands[m.command]?.keys, [ScoreKeys.label(m.key)], m.command.rawValue)
        }
        let all = Set(ScoreKeys.commands.keys).union(NotationMarks.all.map(\.key))
        XCTAssertEqual(all.count, ScoreKeys.commands.count + NotationMarks.all.count, "a key does two things")
        for c in all { XCTAssertFalse("abcdefghrsikq0123456789.,<>()~[]=-^_\\|".contains(c), "\(c) is already a score key") }
        XCTAssertEqual(ScoreHints.shiftLayer(keymap).count, ScoreKeys.shiftLayer.count)
    }
}

final class KeyLearningTests: XCTestCase {
    func testKnownAfterThreeUsesByKeyAndTipsStop() throws {
        var learning = KeyLearning()
        let clef = try XCTUnwrap(Keymap().commands["add.clef"])
        XCTAssertEqual(learning.tip(after: clef), "Add Clef…: next time press ⇧C")
        XCTAssertNotNil(learning.tip(after: clef))
        XCTAssertNotNil(learning.tip(after: clef))
        XCTAssertNil(learning.tip(after: clef), "three tips at most")
        for _ in 0..<KeyLearning.learnedAfter { learning.noteUsed("add.slur", byKey: true) }
        XCTAssertTrue(learning.isLearned("add.slur"))
        let slur = try XCTUnwrap(Keymap().commands["add.slur"])
        XCTAssertNil(learning.tip(after: slur), "a known key needs no tip")
        XCTAssertEqual(KeyLearning(serialized: learning.serialized), learning)
    }

    func testHintsTeachWhatIsntKnownYet() {
        var learning = KeyLearning()
        let first = ScoreHints.hints(for: .notes, learning: learning)
        XCTAssertEqual(first.first?.command, "add.slur")
        XCTAssertLessThanOrEqual(first.count, 4)
        for _ in 0..<3 { learning.noteUsed("add.slur", byKey: true) }
        let later = ScoreHints.hints(for: .notes, learning: learning)
        XCTAssertFalse(later.contains { $0.command == "add.slur" }, "a learnt key gives way")
        XCTAssertEqual(later.first?.command, "add.crescendo")
        // Only keys that apply: nothing for several notes on a lone rest.
        XCTAssertFalse(ScoreHints.hints(for: .rest, learning: KeyLearning(), limit: 9).contains { $0.command == "add.slur" })
    }
}

final class MarkLensTests: XCTestCase {
    /// Marks from the new keys show in the lens straight away, as MusicXML
    /// the lens's renderer reads: fermata shapes, caesura and breath marks
    /// written after the note, harmonics, arpeggios and glissandi.
    func testLensWritesTheNewMarks() throws {
        let text = "{ c'4\\longfermata d'4-\\flageolet \\caesura e'4\\glissando f'4 \\tweak Y-offset 3 \\breathe <c' e'>4\\arpeggio }"
        let tree = SyntaxTree(text)
        let at = try XCTUnwrap(text.utf8.firstIndex(of: UInt8(ascii: "d")))
        let offset = text.utf8.distance(from: text.utf8.startIndex, to: at)
        let xml = try XCTUnwrap(LensScoreBuilder.build(tree: tree, selection: offset..<(offset + 2))).xml
        XCTAssertTrue(xml.contains("<fermata>square</fermata>"), xml)
        XCTAssertTrue(xml.contains("<harmonic/>"), xml)
        XCTAssertTrue(xml.contains("<caesura/>"), xml)
        XCTAssertTrue(xml.contains("<breath-mark/>"), xml)
        XCTAssertTrue(xml.contains("<arpeggiate/>"), xml)
        XCTAssertTrue(xml.contains("<glissando type=\"start\""), xml)
        XCTAssertTrue(xml.contains("<glissando type=\"stop\""), xml)
    }

    func testGhostsForEveryMark() {
        for m in NotationMarks.all {
            for i in m.variants.indices { XCTAssertNotNil(m.ghost(i), "\(m.command) \(i)") }
        }
        XCTAssertEqual(MarkGhost.forPostEvent("^\\fermata")?.glyph, "\u{E4C0}")
        XCTAssertEqual(MarkGhost.forPostEvent("_.")?.glyph, "\u{E4A2}")
        XCTAssertEqual(MarkGhost.forPostEvent("\\laissezVibrer")?.text, "l.v.")
    }
}

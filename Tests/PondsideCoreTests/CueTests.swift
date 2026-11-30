import XCTest
@testable import PondsideCore

/// Electronics cues (`q`): placed at the selection's start on the score's cue
/// voice, selectable by their `\ecue`, deleted with their empty skip.
final class CueTests: XCTestCase {
    private func place(_ text: String, event: Int, file: StaticString = #filePath, line: UInt = #line) throws -> (String, CueStaves.Placement) {
        let tree = SyntaxTree(text)
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [tree]), file: file, line: line)
        let placed = try XCTUnwrap(CueStaves.insert(label: CueStaves.nextLabel(trees: [tree]), at: tree.events[event].range.lowerBound,
                                                    file: 0, into: target, trees: [tree], parse: { SyntaxTree($1) }),
                                   file: file, line: line)
        let result = (placed.edits[0] ?? []).apply(to: text)
        XCTAssertEqual(SyntaxTree(result).reconstructed, result, file: file, line: line)
        return (result, placed)
    }

    func testCueUsesGridMomentInsideSelectedWholeNote() throws {
        let text = "fl = { c'1 }\ncues = { s4*0\\ecue \"1\" s1 }\n\\score { << \\new Staff \\fl \\new Staff \\cues >> }"
        let tree = SyntaxTree(text)
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [tree]))
        let placed = try XCTUnwrap(CueStaves.insert(label: "2", at: tree.events[0].range.lowerBound, file: 0,
            into: target, trees: [tree], moment: LensFraction(3, 4), parse: { SyntaxTree($1) }))
        let result = try XCTUnwrap(placed.edits[0]).apply(to: text)
        XCTAssertTrue(result.contains("fl = { c'1 }"), result)
        XCTAssertTrue(result.contains("s4*3 s4*0\\ecue \"2\" s4"), result)
        XCTAssertFalse(placed.snapped)
        XCTAssertNil(placed.existing)
        let updated = SyntaxTree(result)
        let cue = try XCTUnwrap(updated.cues.first { $0.label == "2" })
        XCTAssertEqual(CueStaves.appearances(in: updated, root: updated)[cue.command]?.moment, LensFraction(3, 4))
    }

    func testFindsCuesAndTheirLabels() {
        let tree = SyntaxTree("c = { s4*0\\ecue \"1\" \\edesc \"x\" s2 s4*0\\ecue \"2\" s2 }")
        XCTAssertEqual(tree.cues.map(\.label), ["1", "2"])
        XCTAssertEqual(tree.string(tree.cues[0].command), "\\ecue \"1\"")
        XCTAssertEqual(tree.cue(at: tree.cues[1].command.lowerBound + 2)?.label, "2")
    }

    /// The cue goes on the voice holding the cues, at the note's moment, splitting the skip.
    func testACueGoesOnTheCueVoiceAtTheSelectionsStart() throws {
        let text = "fl = { c'4 d' e' f' }\ncues = { s4*0\\ecue \"1\" s1 }\n\\score { << \\new Staff \\fl \\new Staff << \\cues >> >> }"
        let (result, placed) = try place(text, event: 2)
        XCTAssertEqual(result.split(separator: "\n")[1], "cues = { s4*0\\ecue \"1\" s2 s4*0\\ecue \"2\" s2 }")
        XCTAssertEqual(placed.label, "2")
        XCTAssertNil(placed.existing)
    }

    /// Before an event with no written duration, that event keeps its own.
    func testTheEventAfterTheCueKeepsItsDuration() throws {
        let text = "cues = { s4*0\\ecue \"1\" s4 s s s }\n\\score { \\new Staff \\cues }"
        let tree = SyntaxTree(text)
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [tree]))
        let s = tree.events.filter { $0.kind == .spacer }
        let placed = try XCTUnwrap(CueStaves.insert(label: "2", at: s[2].range.lowerBound, file: 0, into: target,
                                                    trees: [tree], parse: { SyntaxTree($1) }))
        XCTAssertEqual(placed.edits[0]?.apply(to: text).split(separator: "\n")[0],
                       "cues = { s4*0\\ecue \"1\" s4 s4*0\\ecue \"2\" s4 s s }")
    }

    /// With no cues yet, the electronics staff takes the first.
    func testTheFirstCueGoesOnTheElectronicsStaff() throws {
        let text = "fl = { c'4 d' e' f' }\nel = { s1 }\n\\score { << \\new Staff \\fl \\new Staff = \"elec\" \\el >> }"
        let (result, _) = try place(text, event: 3)
        XCTAssertEqual(result.split(separator: "\n")[1], "el = { s4*3 s4*0\\ecue \"1\" s4 }")
    }

    /// A layout cue voice whose skip is still written at a bar's old meter
    /// (unmetered entry made bar B 3/4; its skip says `s4*7`): the cue
    /// lands at the music's real moment, from the anchors, not the written lengths.
    func testACueInAnEvaluatedLayoutFollowsItsAnchors() throws {
        let text = """
        % pondside-structure v1
        pondsideBarA = { \\time 4/4 s1*4/4 }
        pondsideBarB = { \\time 3/4 s1*3/4 }
        pondsideBarC = { \\time 3/4 s1*3/4 }
        pondsideTimeline = #(make-sequential-music (map (lambda (name) name) '(pondsideBarA pondsideBarB pondsideBarC)))
        fl = { \\pondsideMeasure \\pondsideBarA { c'1 } | \\pondsideMeasure \\pondsideBarB { d'2 e'4 } | \\pondsideMeasure \\pondsideBarC { f'2. } | }
        cues = {
          \\pondsideLayout #'(
            (SkipEvent 0/1 0/1 (pondsideBarA . 0) (pondsideBarA . 0))
            (SkipEvent 1/1 1/1 (pondsideBarA . 0) (pondsideBarA . 1))
            (SkipEvent 7/4 7/4 (pondsideBarB . 0/1) (pondsideBarB . 1))
            (SkipEvent 3/4 3/4 (pondsideBarC . 0/1) (pondsideBarC . 1))
          ) \\pondsideTimeline {
          s4*0\\ecue "1" s1 |
          s4*7 |
          s4*3 |
          }
        }
        \\score { << \\new Staff \\fl \\new Staff \\cues >> }
        """
        func placed(atNote n: Int) throws -> String {
            let tree = SyntaxTree(text)
            let note = tree.events.indices.filter { tree.events[$0].kind == .note }[n]
            let (result, _) = try place(text, event: note)
            let anchors = StructuralEditing.layoutAnchorEditsInAfter(before: tree, after: SyntaxTree(result), root: tree)
            return anchors.apply(to: result)
        }
        // Bar C's first note: before bar C's skip, not 3/4 into bar B's.
        let atC = try placed(atNote: 3)
        XCTAssertTrue(atC.contains("s4*7 |\n  s4*0\\ecue \"2\" s4*3 |"), atC)
        XCTAssertTrue(atC.contains("(SkipEvent 0/1 0/1 (pondsideBarC . 0/1) (pondsideBarB . 1))"), atC)
        // Bar B's third beat: the skip split in the time it stands for, at 2/3 of the bar.
        let inB = try placed(atNote: 2)
        XCTAssertTrue(inB.contains("s2 s4*0\\ecue \"2\" s4 |"), inB)
        XCTAssertTrue(inB.contains("(SkipEvent 1/2 1/2 (pondsideBarB . 0/1) (pondsideBarB . 2/3))"), inB)
        XCTAssertTrue(inB.contains("(SkipEvent 1/4 1/4 (pondsideBarB . 2/3) (pondsideBarB . 1))"), inB)
    }

    /// A bar holding `<< { notes } \new Voice { skips } >>` (an improvisation
    /// box's voice beside its notes): a cue at the second branch's first
    /// skip goes at the bar's start, where that skip starts, not where the
    /// first branch ends (the next bar).
    func testACueAtALaterBranchOfABarStartsWithIt() throws {
        let text = """
        % pondside-structure v1
        pondsideBarA = { \\time 4/4 s1*4/4 }
        pondsideBarB = { \\time 4/4 s1*4/4 }
        pondsideBarC = { \\time 4/4 s1*4/4 }
        pondsideTimeline = #(make-sequential-music (map (lambda (name) name) '(pondsideBarA pondsideBarB pondsideBarC)))
        fl = { \\pondsideMeasure \\pondsideBarA { c'1 } | \\pondsideMeasure \\pondsideBarB { << { d'2 e'2 } \\new Voice { s2\\startBox s2\\stopBox } >> } | \\pondsideMeasure \\pondsideBarC { f'1 } | }
        cues = { s4*0\\ecue "1" s1*3 }
        \\score { << \\new Staff \\fl \\new Staff \\cues >> }
        """
        let tree = SyntaxTree(text)
        let box = try XCTUnwrap(tree.events.firstIndex { tree.string($0.range) == "s2" })
        let (result, _) = try place(text, event: box)
        XCTAssertTrue(result.contains("cues = { s4*0\\ecue \"1\" s1 s4*0\\ecue \"2\" s1*2 }"), result)
    }

    /// A layout cue voice whose music stops before the score does (it ends
    /// with bar A): a cue in bar C pads the gap with a skip anchored for
    /// its time, so it lands at bar C, not on the voice's last moment. A
    /// second `q` there finds that cue; one in bar D goes after it.
    func testACuePastTheEndOfALayoutVoiceKeepsItsMoment() throws {
        var text = """
        % pondside-structure v1
        pondsideBarA = { \\time 4/4 s1*4/4 }
        pondsideBarB = { \\time 3/4 s1*3/4 }
        pondsideBarC = { \\time 3/4 s1*3/4 }
        pondsideBarD = { \\time 3/4 s1*3/4 }
        pondsideTimeline = #(make-sequential-music (map (lambda (name) name) '(pondsideBarA pondsideBarB pondsideBarC pondsideBarD)))
        fl = { \\pondsideMeasure \\pondsideBarA { c'1 } | \\pondsideMeasure \\pondsideBarB { d'2. } | \\pondsideMeasure \\pondsideBarC { e'2. } | \\pondsideMeasure \\pondsideBarD { f'2. } | }
        cues = {
          \\pondsideLayout #'(
            (SkipEvent 0/1 0/1 (pondsideBarA . 0) (pondsideBarA . 0))
            (SkipEvent 1/1 1/1 (pondsideBarA . 0) (pondsideBarA . 1))
          ) \\pondsideTimeline {
          s4*0\\ecue "1" s1
          }
        }
        \\score { << \\new Staff \\fl \\new Staff \\cues >> }
        """
        func add(atNote n: Int) throws -> CueStaves.Placement {
            let tree = SyntaxTree(text)
            let note = tree.events.indices.filter { tree.events[$0].kind == .note }[n]
            let (result, placed) = try place(text, event: note)
            let anchors = StructuralEditing.layoutAnchorEditsInAfter(before: tree, after: SyntaxTree(result), root: tree)
            text = anchors.apply(to: result)
            return placed
        }
        func moment(_ label: String) -> LensFraction? {
            let tree = SyntaxTree(text)
            let cue = tree.cues.first { $0.label == label }!
            return CollectionTimeline(tree: tree, root: tree, at: cue.command.lowerBound)?.moment(at: cue.command.lowerBound)
        }
        XCTAssertNil(try add(atNote: 2).existing)
        XCTAssertTrue(text.contains("s4*0\\ecue \"1\" s1 s4*3 s4*0\\ecue \"2\""), text)
        XCTAssertTrue(text.contains("(SkipEvent 3/4 3/4 (pondsideBarB . 0/1) (pondsideBarB . 1))"), text)
        XCTAssertEqual(moment("1"), .zero)
        XCTAssertEqual(moment("2"), LensFraction(7, 4))
        XCTAssertEqual(try add(atNote: 2).existing?.label, "2")
        XCTAssertNil(try add(atNote: 3).existing)
        XCTAssertEqual(moment("2"), LensFraction(7, 4))
        XCTAssertEqual(moment("3"), LensFraction(10, 4))
    }

    /// Music added after a voice's last skip goes after what rides on it:
    /// cue 1 stays on its own `s4*0`.
    func testACueAtTheVoicesEndLeavesTheLastCueOnItsSkip() throws {
        let text = "fl = { c'4 d' e' f' }\ncues = { s2 s4*0\\ecue \"1\" }\n\\score { << \\new Staff \\fl \\new Staff \\cues >> }"
        let (result, _) = try place(text, event: 3)
        XCTAssertEqual(result.split(separator: "\n")[1], "cues = { s2 s4*0\\ecue \"1\" s4 s4*0\\ecue \"2\" }")
    }

    func testACueAlreadyAtTheMomentIsReturned() throws {
        let text = "fl = { c'4 d' }\ncues = { s4*0\\ecue \"1\" s2 }\n\\score { << \\new Staff \\fl \\new Staff \\cues >> }"
        let (result, placed) = try place(text, event: 0)
        XCTAssertEqual(result, text)
        XCTAssertEqual(placed.existing?.label, "1")
    }

    /// Deleting takes the empty skip too, but not one that carries more.
    func testDeletingACue() {
        let cases = [
            ("c = { s2 s4*0\\ecue \"3\" s2 }", "c = { s2 s2 }"),
            ("c = { s2 s4*0\\ecue \"3\" \\edesc \"swells\" s2 }", "c = { s2 s4*0 \\edesc \"swells\" s2 }"),
            ("c = { c'4\\ecue \"3\" d' }", "c = { c'4 d' }"),
        ]
        for (text, expected) in cases {
            let tree = SyntaxTree(text)
            let edit = ScoreEditor(tree).deleteCue(tree.cues[0])
            XCTAssertEqual(edit?.edits.apply(to: text), expected, text)
        }
    }

    func testNextLabelFollowsTheHighestNumber() {
        XCTAssertEqual(CueStaves.nextLabel(trees: [SyntaxTree("c = { s4*0\\ecue \"7\" s4*0\\ecue \"FxSwell\" s4*0\\ecue \"3\" }")]), "8")
        XCTAssertEqual(CueStaves.nextLabel(trees: [SyntaxTree("c = { s1 }")]), "1")
    }

    /// A cue added between numbered cues takes the number of the one after
    /// it, and the cues from there move up by one, in the same edit.
    func testACueBetweenCuesTakesItsPlaceInTheNumbering() throws {
        let text = "fl = { c'1 c'1 c'1 }\ncues = { s4*0\\ecue \"1\" s1 s1 s4*0\\ecue \"2\" s1 }\n\\score { << \\new Staff \\fl \\new Staff \\cues >> }"
        let tree = SyntaxTree(text)
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [tree]))
        let placed = try XCTUnwrap(CueStaves.insertNext(at: tree.events[1].range.lowerBound, file: 0, into: target,
                                                        trees: [tree], parse: { SyntaxTree($1) }))
        XCTAssertEqual(placed.label, "2")
        XCTAssertEqual(placed.renames, ["2": "3"])
        let result = try XCTUnwrap(placed.edits[0]).apply(to: text)
        XCTAssertEqual(SyntaxTree(result).cues.map(\.label), ["1", "2", "3"], result)
        XCTAssertTrue(result.contains("s4*0\\ecue \"1\" s1 s4*0\\ecue \"2\" s1 s4*0\\ecue \"3\" s1"), result)
    }

    /// The lens keeps an engraved cue's box while a cue stands at its place:
    /// the cues an insertion relabels keep theirs, so they don't vanish
    /// from the page until the next engraving.
    func testRelabelledCuesKeepTheirPlaces() throws {
        let text = "fl = { c'1 c'1 c'1 }\ncues = { s4*0\\ecue \"1\" s1 s1 s4*0\\ecue \"2\" s1 }\n\\score { << \\new Staff \\fl \\new Staff \\cues >> }"
        let tree = SyntaxTree(text)
        let before = Array(CueStaves.appearances(in: tree, root: tree).values)
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [tree]))
        let placed = try XCTUnwrap(CueStaves.insertNext(at: tree.events[1].range.lowerBound, file: 0, into: target,
                                                        trees: [tree], parse: { SyntaxTree($1) }))
        XCTAssertEqual(placed.renames, ["2": "3"])
        let result = SyntaxTree(try XCTUnwrap(placed.edits[0]).apply(to: text))
        let after = Set(CueStaves.appearances(in: result, root: result).values)
        XCTAssertEqual(after.count, 3, result.text)
        // Old cue 2 is now cue 3: its appearance is gone, its place is not.
        let relabelled = try XCTUnwrap(before.first { $0.moment != .zero })
        XCTAssertFalse(after.contains(relabelled))
        XCTAssertEqual(Set(after.map(\.place)).intersection(before.map(\.place)), Set(before.map(\.place)))
    }

    func testACueAfterTheLastOrBeforeOutOfOrderNumbersIsNumberedLast() throws {
        let text = "fl = { c'1 c'1 c'1 }\ncues = { s4*0\\ecue \"1\" s1 s4*0\\ecue \"2\" s1 s1 }\n\\score { << \\new Staff \\fl \\new Staff \\cues >> }"
        let tree = SyntaxTree(text)
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [tree]))
        let last = try XCTUnwrap(CueStaves.insertNext(at: tree.events[2].range.lowerBound, file: 0, into: target,
                                                      trees: [tree], parse: { SyntaxTree($1) }))
        XCTAssertEqual(last.label, "3")
        XCTAssertTrue(last.renames.isEmpty)
        XCTAssertEqual(CueStaves.label(at: LensFraction(1, 2), trees: [SyntaxTree("c = { s4*0\\ecue \"5\" s1 s4*0\\ecue \"2\" s1 }")]).label, "6")
        // The first cue of the score, before cue 1.
        let first = CueStaves.label(at: LensFraction(0), trees: [SyntaxTree("c = { s1 s4*0\\ecue \"1\" s1 s4*0\\ecue \"Fx\" s1 s4*0\\ecue \"2\" s1 }")])
        XCTAssertEqual(first.label, "1")
        XCTAssertEqual(first.renames, ["1": "2", "2": "3"])
    }
}

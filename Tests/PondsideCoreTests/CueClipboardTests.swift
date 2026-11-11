import XCTest
@testable import PondsideCore

final class CueClipboardTests: XCTestCase {
    private let score = "fl = { c'4 d' e' f' g' a' b' c'' }\ncues = { s4*0\\ecue \"1\" s2 s4*0\\ecueToCaesura \"wind\" s1. }\n\\score { << \\new Staff \\fl \\new Staff \\cues >> }"

    func testCopiesOnlyCueCommandsWithRelativeSpacing() throws {
        let tree = SyntaxTree(score)
        let clip = try XCTUnwrap(CueClipboard.copy(tree.cues, in: tree))
        XCTAssertEqual(clip.items.map(\.moment), [.zero, LensFraction(1, 2)])
        XCTAssertEqual(CueClipboard.read(clip.text)?.text, clip.text)
        XCTAssertTrue(clip.text.contains("\\ecueToCaesura \"wind\""))
        XCTAssertFalse(clip.text.contains("c'"))
    }

    func testCutAndPasteKeepsLabelsAndMusicAndIsReversible() throws {
        let tree = SyntaxTree(score)
        let clip = try XCTUnwrap(CueClipboard.copy(tree.cues, in: tree))
        let cut = try XCTUnwrap(ScoreEditor(tree).deleteCues(tree.cues))
        let afterCut = cut.edits.apply(to: score)
        XCTAssertTrue(SyntaxTree(afterCut).cues.isEmpty)
        XCTAssertEqual(cut.edits.inverse(original: Array(score.utf8)).apply(to: afterCut), score)
        let moved = SyntaxTree(afterCut)
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [moved]))
        let paste = try XCTUnwrap(CueStaves.paste(clip, at: moved.events[1].range.lowerBound, file: 0, into: target,
                                                trees: [moved], parse: { SyntaxTree($1) }))
        XCTAssertEqual(paste.labels, ["1", "wind"])
        let edits = try XCTUnwrap(paste.edits[0])
        let result = edits.apply(to: afterCut)
        let proposed = SyntaxTree(result)
        XCTAssertEqual(proposed.reconstructed, result)
        let timeline = try XCTUnwrap(CollectionTimeline(tree: proposed, root: nil, at: proposed.cues[0].command.lowerBound))
        XCTAssertEqual(proposed.cues.compactMap { timeline.moment(at: $0.command.lowerBound) }, [LensFraction(1, 4), LensFraction(3, 4)])
        XCTAssertEqual(proposed.notes.map(\.absolute), tree.notes.map(\.absolute))
        XCTAssertEqual(proposed.events.filter { $0.kind != .spacer }.map(\.effectiveDuration), tree.events.filter { $0.kind != .spacer }.map(\.effectiveDuration))
        XCTAssertEqual(edits.inverse(original: Array(afterCut.utf8)).apply(to: result), afterCut)
    }

    func testCopyPasteAllocatesUnusedLabelsAndKeepsCommandVariant() throws {
        let tree = SyntaxTree(score)
        let clip = try XCTUnwrap(CueClipboard.copy([tree.cues[1]], in: tree))
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [tree]))
        let paste = try XCTUnwrap(CueStaves.paste(clip, at: tree.events[1].range.lowerBound, file: 0, into: target,
                                                trees: [tree], parse: { SyntaxTree($1) }))
        XCTAssertEqual(paste.labels, ["2"])
        XCTAssertTrue(paste.edits[0]!.apply(to: score).contains("\\ecueToCaesura \"2\""))
    }

    func testAnOccupiedMomentRefusesTheWholePaste() throws {
        let tree = SyntaxTree(score)
        let clip = try XCTUnwrap(CueClipboard.copy(tree.cues, in: tree))
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [tree]))
        XCTAssertNil(CueStaves.paste(clip, at: tree.events[0].range.lowerBound, file: 0, into: target,
                                   trees: [tree], parse: { SyntaxTree($1) }))
        // First insertion could fit, but the second hits the existing cue at 1/2.
        let laterCollision = CueClipboard(items: [clip.items[0], .init(command: "\\ecue \"other\"", label: "other", moment: LensFraction(1, 4))])
        XCTAssertNil(CueStaves.paste(laterCollision, at: tree.events[1].range.lowerBound, file: 0, into: target,
                                   trees: [tree], parse: { SyntaxTree($1) }))
    }

    func testClipboardRejectsNotesAndExtraCommands() {
        XCTAssertNil(CueClipboard.read("{ c'4\\ecue \"1\" }"))
        XCTAssertNil(CueClipboard.read("% Pondside cues\npondsideClipboardCues = { s4*0\\ecue \"1\" \\include \"elsewhere.ily\" }"))
        XCTAssertNil(CueClipboard.read("not LilyPond"))
    }

    func testCuesInDifferentVoicesAreNotFlattened() {
        let tree = SyntaxTree("aCues = { s4*0\\ecue \"1\" s1 }\nbCues = { s4*0\\ecue \"2\" s1 }")
        XCTAssertNil(CueClipboard.copy(tree.cues, in: tree))
    }

    func testCrossFilePasteUsesDestinationCueVoice() throws {
        let trees = [SyntaxTree("\\score { << \\new Staff \\fl \\new Staff \\cues >> }"),
                     SyntaxTree("fl = { c'4 d' e' f' }"),
                     SyntaxTree("cues = { s4*0\\ecue \"1\" s1 }")]
        let clip = try XCTUnwrap(CueClipboard.copy(trees[2].cues, in: trees[2]))
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: trees))
        let paste = try XCTUnwrap(CueStaves.paste(clip, at: trees[1].events[2].range.lowerBound, file: 1, into: target,
                                                trees: trees, parse: { SyntaxTree($1) }))
        XCTAssertEqual(paste.file, 2)
        XCTAssertEqual(Set(paste.edits.keys), [2])
        XCTAssertTrue(paste.edits[2]!.apply(to: trees[2].text).contains("s2 s4*0\\ecue \"2\" s2"))
    }

    func testRawCueCommandFromSourceCanBePasted() throws {
        let clip = try XCTUnwrap(CueClipboard.read("  \\ecueToCaesura \"air\" \n"))
        XCTAssertEqual(clip.items[0].label, "air")
        XCTAssertEqual(clip.items[0].moment, .zero)
    }

    func testSnappingDoesNotDuplicateAnExistingCue() throws {
        let tree = SyntaxTree("fl = { c'4 d' e' f' }\ncues = { c'2 s4*0\\ecue \"1\" s2 }")
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [tree]))
        let clip = try XCTUnwrap(CueClipboard.read("\\ecue \"2\""))
        XCTAssertNil(CueStaves.paste(clip, at: tree.events[1].range.lowerBound, file: 0, into: target,
                                   trees: [tree], parse: { SyntaxTree($1) }))
    }

    func testCueAppearanceTracksUndoAndMovesWithoutDependingOnByteOffsets() throws {
        let tree = SyntaxTree(score)
        let old = Set(CueStaves.appearances(in: tree).values)
        let shifted = SyntaxTree("% inserted before the music\n" + score)
        XCTAssertEqual(Set(CueStaves.appearances(in: shifted).values), old)
        let edit = try XCTUnwrap(ScoreEditor(tree).deleteCues(tree.cues))
        let removed = edit.edits.apply(to: score)
        XCTAssertTrue(CueStaves.appearances(in: SyntaxTree(removed)).isEmpty)
        let restored = edit.edits.inverse(original: tree.bytes).apply(to: removed)
        XCTAssertEqual(Set(CueStaves.appearances(in: SyntaxTree(restored)).values), old)
    }

    func testBatchPasteInManagedLayoutKeepsAnchorsAndCueMoments() throws {
        let text = """
        % pondside-structure v1
        pondsideBarA = { \\time 4/4 s1*4/4 }
        pondsideTimeline = #(make-sequential-music (map (lambda (name) name) '(pondsideBarA)))
        fl = { \\pondsideMeasure \\pondsideBarA { c'4 d' e' f' } | }
        cues = { \\pondsideLayout #'(
          (SkipEvent 0/1 0/1 (pondsideBarA . 0) (pondsideBarA . 0))
          (SkipEvent 1/1 1/1 (pondsideBarA . 0) (pondsideBarA . 1))
        ) \\pondsideTimeline { s4*0\\ecue "1" s1 | } }
        \\score { << \\new Staff \\fl \\new Staff \\cues >> }
        """
        let tree = SyntaxTree(text)
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [tree]))
        let source = SyntaxTree("clipCues = { s4*0\\ecue \"a\" s4 s4*0\\ecue \"b\" }")
        let clip = try XCTUnwrap(CueClipboard.copy(source.cues, in: source))
        let note = try XCTUnwrap(tree.events.first { !$0.notes.isEmpty && tree.notes[$0.notes[0]].absolute.step == 1 })
        let pasted = try XCTUnwrap(CueStaves.paste(clip, at: note.range.lowerBound, file: 0, into: target,
                                                 trees: [tree], parse: { SyntaxTree($1) }))
        let result = SyntaxTree(pasted.edits[0]!.apply(to: text))
        let appearances = CueStaves.appearances(in: result, root: result)
        XCTAssertEqual(result.cues.compactMap { appearances[$0.command]?.moment }, [.zero, LensFraction(1, 4), LensFraction(1, 2)])
        XCTAssertTrue(result.text.contains("(SkipEvent 1/4 1/4"))
    }

    func testFreshLabelsDoNotStealUnusedLabelsInTheSamePaste() throws {
        let tree = SyntaxTree(score)
        let source = SyntaxTree("clipCues = { s4*0\\ecue \"1\" s4 s4*0\\ecue \"2\" }")
        let clip = try XCTUnwrap(CueClipboard.copy(source.cues, in: source))
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [tree]))
        let pasted = try XCTUnwrap(CueStaves.paste(clip, at: tree.events[4].range.lowerBound, file: 0, into: target,
                                                 trees: [tree], parse: { SyntaxTree($1) }))
        XCTAssertEqual(pasted.labels, ["3", "2"])
    }

    func testCuttingTheLastCueRemembersAnUnusuallyNamedVoice() throws {
        let text = "fl = { c'1 }\ntriggers = { s4*0\\ecue \"1\" s1 }"
        let tree = SyntaxTree(text)
        let clip = try XCTUnwrap(CueClipboard.copy(tree.cues, in: tree))
        let decoded = try XCTUnwrap(CueClipboard.read(clip.text))
        let edit = try XCTUnwrap(ScoreEditor(tree).deleteCues(tree.cues))
        let after = SyntaxTree(edit.edits.apply(to: text))
        let target = try XCTUnwrap(CueStaves.cueVoice(trees: [after], preferredName: decoded.voiceName))
        XCTAssertEqual(target.name, "triggers")
    }

}

import XCTest
@testable import PondsideCore

/// A cue added to (or removed from) an evaluated layout voice keeps the
/// voice's `\pondsideLayout` anchors in step, so LilyPond still accepts it.
final class LayoutAnchorsTests: XCTestCase {
    private let root = """
    pondsideBarA = { \\time 4/4 s1*4/4 }
    pondsideBarB = { \\time 3/4 s1*3/4 }
    pondsideTimeline = #(make-sequential-music (map (lambda (name) name) '(pondsideBarA pondsideBarB)))
    """

    private func voice(_ anchors: String, _ body: String) -> String {
        "cues = {\n  \\pondsideLayout #'(\n    \(anchors)\n  ) \\pondsideTimeline {\n  \(body)\n  }\n}\n"
    }

    private func fixed(_ before: String, _ after: String) -> String {
        let edits = StructuralEditing.layoutAnchorEditsInAfter(before: SyntaxTree(before), after: SyntaxTree(after), root: SyntaxTree(root))
        return edits.apply(to: after)
    }

    func testACueSplittingASkipSplitsItsAnchor() {
        let anchor = "(SkipEvent 7/4 7/4 (pondsideBarA . 0) (pondsideBarB . 1))"
        let before = voice(anchor, "s4*7 |")
        let after = voice(anchor, #"s4*2 s4*0\ecue "1" s4*5 |"#)
        XCTAssertEqual(fixed(before, after), voice("""
        (SkipEvent 1/2 1/2 (pondsideBarA . 0) (pondsideBarA . 1/2))
            (SkipEvent 0/1 0/1 (pondsideBarA . 1/2) (pondsideBarA . 1/2))
            (SkipEvent 5/4 5/4 (pondsideBarA . 1/2) (pondsideBarB . 1))
        """, #"s4*2 s4*0\ecue "1" s4*5 |"#))
    }

    func testACueBeforeASkipAddsAZeroAnchorAndKeepsTheRestVerbatim() {
        let anchors = "(SkipEvent 1/1 1/1 (pondsideBarA . 0) (pondsideBarA . 1))\n    (SkipEvent 3/4 3/4 (pondsideBarB . 0/1) (pondsideBarB . 1))"
        let before = voice(anchors, "s1 |\n  s4*3 |")
        let after = voice(anchors, "s1 |\n  s4*0\\ecue \"2\" s4*3 |")
        XCTAssertEqual(fixed(before, after), voice("""
        (SkipEvent 1/1 1/1 (pondsideBarA . 0) (pondsideBarA . 1))
            (SkipEvent 0/1 0/1 (pondsideBarB . 0/1) (pondsideBarA . 1))
            (SkipEvent 3/4 3/4 (pondsideBarB . 0/1) (pondsideBarB . 1))
        """, "s1 |\n  s4*0\\ecue \"2\" s4*3 |"))
    }

    /// `q` before numbered cues relabels every cue after it: those skips
    /// keep their anchors, even where their written lengths aren't the time
    /// they stand for (`s4*7` over a 3/4 bar), so neither the new cue nor
    /// the later ones move (m. 48 of the test score).
    func testRelabelledCuesAfterAnInsertionKeepTheirAnchors() {
        let root = """
        pondsideBarA = { \\time 3/4 s1*3/4 }
        pondsideBarB = { \\time 9/4 s1*9/4 }
        pondsideBarC = { \\time 3/4 s1*3/4 }
        pondsideTimeline = #(make-sequential-music (map (lambda (name) name) '(pondsideBarA pondsideBarB pondsideBarC)))
        """
        let kept = ["(SkipEvent 0/1 0/1 (pondsideBarA . 0) (pondsideBarA . 0))",
                    "(SkipEvent 0/1 0/1 (pondsideBarC . 0) (pondsideBarB . 1))",
                    "(SkipEvent 7/4 7/4 (pondsideBarC . 0) (pondsideBarC . 1))"]
        let anchors = [kept[0], "(SkipEvent 3/1 3/1 (pondsideBarA . 0) (pondsideBarB . 1))", kept[1], kept[2]]
        let before = voice(anchors.joined(separator: "\n    "), #"s4*0\ecue "1" s1*3 s4*0\ecue "2" s4*7 |"#)
        let body = #"s4*0\ecue "1" s4*3 s4*0\ecue "2" s4*9 s4*0\ecue "3" s4*7 |"#
        let after = voice(anchors.joined(separator: "\n    "), body)
        let edits = StructuralEditing.layoutAnchorEditsInAfter(before: SyntaxTree(before), after: SyntaxTree(after), root: SyntaxTree(root))
        XCTAssertEqual(edits.apply(to: after), voice([
            kept[0],
            "(SkipEvent 3/4 3/4 (pondsideBarA . 0) (pondsideBarA . 1))",
            "(SkipEvent 0/1 0/1 (pondsideBarB . 0/1) (pondsideBarA . 1))",
            "(SkipEvent 9/4 9/4 (pondsideBarB . 0/1) (pondsideBarB . 1))",
            kept[1], kept[2],
        ].joined(separator: "\n    "), body))
    }

    func testAnEditOutsideLayoutsChangesNothing() {
        let text = voice("(SkipEvent 7/4 7/4 (pondsideBarA . 0) (pondsideBarB . 1))", "s4*7 |")
        XCTAssertTrue(StructuralEditing.layoutAnchorEdits(before: SyntaxTree(text), after: SyntaxTree(text + "x = 1\n"), root: SyntaxTree(root)).isEmpty)
    }
}

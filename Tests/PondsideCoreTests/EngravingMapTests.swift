import XCTest
@testable import PondsideCore

/// Edits made before the engraving lands are mapped span by span, so the
/// music between two edits keeps its exact place on the engraved page.
final class EngravingMapTests: XCTestCase {
    private func utf16(_ needle: String, in text: String, from: Int = 0) -> Int {
        let units = Array(text.utf16), n = Array(needle.utf16)
        for i in from...(units.count - n.count) where Array(units[i..<i + n.count]) == n { return i }
        return -1
    }

    /// Applying the hunks' new text in order gives the new text back.
    private func rebuild(_ old: String, _ new: String, _ hunks: [TextHunk]) -> String {
        let a = Array(old.utf16), b = Array(new.utf16)
        var out: [UInt16] = [], oldAt = 0, newAt = 0
        for h in hunks {
            out += a[oldAt..<h.oldLocation]
            newAt += h.oldLocation - oldAt
            out += b[newAt..<newAt + h.newLength]
            newAt += h.newLength
            oldAt = h.oldLocation + h.oldLength
        }
        out += a[oldAt...]
        return String(decoding: out, as: UTF16.self)
    }

    func testKnownReplacementsComposeBeforeBackgroundDiff() {
        var map = EngravingMap(engraved: "abcdefghij", current: "abcdefghij")
        map.recordReplacement(in: 7..<8, newLength: 3)
        map.recordReplacement(in: 1..<2, newLength: 2)
        XCTAssertEqual(map.currentOffset(forEngraved: 4), 5)
        XCTAssertEqual(map.currentOffset(forEngraved: 9), 12)
        XCTAssertEqual(map.engravedOffset(forCurrent: 5), 4)
        XCTAssertEqual(map.engravedOffset(forCurrent: 12), 9)
        map.recordReplacement(in: 0..<1, newLength: 0)
        XCTAssertEqual(map.currentOffset(forEngraved: 4), 4)
        XCTAssertEqual(map.engravedOffset(forCurrent: 11), 9)
    }

    func testTwoEditsStayTwoHunks() {
        let old = "{ c'4 d' e' f' | g' a' b' c'' }"
        let new = "{ c'4( d' e') f' | g'( a' b') c'' }"
        let hunks = TextDiff.hunks(from: old, to: new)
        XCTAssertEqual(hunks.count, 4, "\(hunks)")
        XCTAssertEqual(rebuild(old, new, hunks), new)
    }

    func testRebuildsArbitraryEdits() {
        let cases = [("abcdef", "abXdeYf"), ("hello world", "help word!"), ("", "x"), ("x", ""), ("aaa", "aaaa"),
                     ("é𝄞c d", "é𝄞c( d)")]
        for (old, new) in cases {
            XCTAssertEqual(rebuild(old, new, TextDiff.hunks(from: old, to: new)), new, "\(old) → \(new)")
        }
        XCTAssertTrue(TextDiff.hunks(from: "same", to: "same").isEmpty)
    }

    func testTooManyEditsFallBackToOneSpan() {
        let old = String(repeating: "ab", count: 300), new = String(repeating: "cd", count: 300)
        let hunks = TextDiff.hunks(from: old, to: new, maxEdits: 16)
        XCTAssertEqual(hunks.count, 1)
        XCTAssertEqual(rebuild(old, new, hunks), new)
    }

    /// Past the unit limit, lines are compared: a cue added at a voice's
    /// end and its anchors rewritten at its start stay two spans, so the
    /// new cue does not map onto every cue between them.
    func testTooManyUnitsFallBackToLines() {
        let middle = (1...40).map { "  s4*0\\ecue \"\($0)\" s4*7 |\n" }.joined()
        let old = "cues = {\n  #'(\n    (SkipEvent 1 1)\n  ) {\n" + middle + "  s4*10\n  }\n}\n"
        let anchors = String(repeating: "    (SkipEvent 3/4 3/4 (pondsideBarAS . 0/1) (pondsideBarAS . 1))\n", count: 3)
        let new = old.replacingOccurrences(of: "    (SkipEvent 1 1)\n", with: "    (SkipEvent 1 1)\n" + anchors)
            .replacingOccurrences(of: "  s4*10\n", with: "  s4*10 s4*3 s4*0\\ecue \"41\"\n")
        let hunks = TextDiff.hunks(from: old, to: new, maxEdits: 64)
        XCTAssertEqual(rebuild(old, new, hunks), new)
        XCTAssertTrue(hunks.count >= 2, "\(hunks)")
        let map = EngravingMap(engraved: old, current: new)
        let cue = utf16("\\ecue \"41\"", in: new)
        let a = map.engravedOffset(forCurrent: cue), b = map.engravedOffset(forCurrent: cue + 10)
        XCTAssertGreaterThan(a, utf16("\\ecue \"40\"", in: old), "the new cue maps after cue 40, not over every cue")
        XCTAssertEqual(a, b)
        // The rewrites rebuild exactly at any limit.
        for limit in [1, 4, 16, 256] {
            XCTAssertEqual(rebuild(old, new, TextDiff.hunks(from: old, to: new, maxEdits: limit)), new, "\(limit)")
        }
    }

    /// A second slur added before the first one is engraved: the newly
    /// selected notes map to themselves in the engraved text, not back to
    /// the first slur.
    func testASecondEditMapsTheMusicBetweenExactly() {
        let engraved = "{ c'4 d' e' f' | g' a' b' c'' }"
        let current = "{ c'4( d' e') f' | g'( a' b') c'' }"
        let map = EngravingMap(engraved: engraved, current: current)
        let selection = utf16("g'(", in: current)
        XCTAssertEqual(map.engravedOffset(forCurrent: selection), utf16("g'", in: engraved))
        let end = utf16("b')", in: current) + 2
        XCTAssertEqual(map.engravedOffset(forCurrent: end), utf16("b'", in: engraved) + 2)
        // Text between the two edits maps both ways.
        let f = utf16("f'", in: current)
        XCTAssertEqual(map.engravedOffset(forCurrent: f), utf16("f'", in: engraved))
        XCTAssertEqual(map.currentOffset(forEngraved: utf16("f'", in: engraved)), f)
        // Inside inserted text collapses to where it was inserted.
        XCTAssertEqual(map.engravedOffset(forCurrent: utf16("(", in: current) + 1), utf16(" d'", in: engraved))
    }
}

import Foundation
import XCTest
import PondsideCore
import PondsideTiming
@testable import PondsideEngrave

/// View › Show/Hide Collection Indexes and Cue Times: labels placed on the
/// glyphs that the timing rows' source positions produced.
final class ScoreAnnotationsTests: XCTestCase {
    private func glyph(_ x: Double, line: Int, character: Int, path: String = "/score/piece.ly") -> Graphic {
        let r = Rect(x: x, y: 10, width: 1, height: 1)
        return Graphic(content: .path(.rect(r), fill: RGBA(0, 0, 0), stroke: nil, style: StrokeStyle(width: 0)), bounds: r,
                       link: PointAndClickLocation(path: path, line: line, character: character, column: character + 1))
    }

    private func page(_ graphics: [Graphic]) -> EngravedPage {
        EngravedPage(widthMM: 210, heightMM: 297, viewBox: Rect(x: 0, y: 0, width: 200, height: 280), graphics: graphics)
    }

    /// Quarter = 60: one whole note is four seconds.
    private let log = TimingLog(parsing: [
        "0\t1\ttempo\t60",
        "0\t1\ttext\tcue 1\tpiece.ly\t3\t4",
        "0\t1\tcnote\telecUp\t60\t0\tpiece.ly\t3\t20",
        "0\t1\tcnote\telecUp\t64\t1\tpiece.ly\t3\t23",
        "1\t2\tcnote\telecUp\t62\t0\tpiece.ly\t4\t8",
        "33/2\t17\ttext\tcue 2\tpiece.ly\t5\t2",
        "1\t2\tcnote\telecDown\t48\t0\tpiece.ly\t6\t8",
    ].joined(separator: "\n"))

    func testCollectionsAreNumberedOnTheirOwnStaff() {
        let pages = [page([glyph(10, line: 3, character: 20), glyph(12, line: 3, character: 23)]),
                     page([glyph(30, line: 4, character: 8), glyph(50, line: 6, character: 8)])]
        let labels = ScoreAnnotations.collections(log: log, pages: pages)
        XCTAssertEqual(labels.map(\.text), ["ec[0]", "ec[1]", "elecDown[0]"])
        XCTAssertEqual(labels.map(\.page), [0, 1, 1])
        // The whole collection: both of its notes.
        XCTAssertEqual(labels[0].bounds, Rect(x: 10, y: 10, width: 3, height: 1))
    }

    func testCueTimesSitOnTheirCuesAndSkipCuesNotOnThePage() {
        let pages = [page([glyph(5, line: 3, character: 4), glyph(5, line: 3, character: 4, path: "/elsewhere/other.ly")])]
        let labels = ScoreAnnotations.cueTimes(log: log, pages: pages)
        XCTAssertEqual(labels.map(\.text), ["0:00.0"], "cue 2 has no glyph here; another file's glyph at 3:4 is not cue 1's")
        XCTAssertEqual(labels.first?.bounds, Rect(x: 5, y: 10, width: 1, height: 1))
    }

    func testClock() {
        XCTAssertEqual(ScoreAnnotations.clock(0), "0:00.0")
        XCTAssertEqual(ScoreAnnotations.clock(64.9), "1:04.9")
        XCTAssertEqual(ScoreAnnotations.clock(59.96), "1:00.0")
        XCTAssertEqual(ScoreAnnotations.clock(600.04), "10:00.0")
        XCTAssertEqual(ScoreAnnotations.clock(-1), "0:00.0")
    }
}

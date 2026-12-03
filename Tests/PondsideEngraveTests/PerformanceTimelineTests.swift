import XCTest
import PondsideCore
import PondsideTiming
@testable import PondsideEngrave

/// The performance app's system cards: one per system the playhead knows,
/// each with source timing (a deploy refuses a card without it).
final class PerformanceTimelineTests: XCTestCase {
    private func staff(at top: Double) -> [Graphic] {
        (0..<5).map { i in
            let y = top + Double(i)
            return Graphic(content: .path(VectorPath([.move(Point(0, y)), .line(Point(100, y))]),
                                          fill: nil, stroke: .black, style: StrokeStyle(width: 0.1)),
                           bounds: Rect(x: 0, y: y, width: 100, height: 0))
        }
    }

    private func notehead(x: Double, y: Double, line: Int) -> Graphic {
        Graphic(content: .path(.ellipse(center: Point(x, y), rx: 0.6, ry: 0.5), fill: .black, stroke: nil,
                               style: StrokeStyle(width: 0.1)),
                bounds: Rect(x: x - 0.6, y: y - 0.5, width: 1.2, height: 1),
                link: PointAndClickLocation(path: "/score.ly", line: line, character: 5, column: 6))
    }

    private func page(_ graphics: [Graphic]) -> EngravedPage {
        EngravedPage(widthMM: 210, heightMM: 297, viewBox: Rect(x: 0, y: 0, width: 100, height: 140), graphics: graphics)
    }

    /// A legend page with an example staff and no timed music, then a
    /// system whose start delimiter joins the flute staff to an electronics
    /// staff far below it with no notes: one card, timed.
    func testCardsFollowThePlayheadsSystemsOnTimedPages() {
        let legend = page(staff(at: 20))
        let delimiter = Graphic(content: .path(VectorPath([.move(Point(0.05, 10)), .line(Point(0.05, 34))]),
                                               fill: nil, stroke: .black, style: StrokeStyle(width: 0.1)),
                                bounds: Rect(x: 0, y: 10, width: 0.1, height: 24))
        let music = page(staff(at: 10) + staff(at: 30) + [delimiter,
                         notehead(x: 20, y: 12, line: 4), notehead(x: 60, y: 12, line: 5)])
        XCTAssertEqual(EngravedPage.systems(of: music.staves).count, 2, "the staff gaps alone split the system")
        let rows = [4, 5].enumerated().map { i, line in
            TimingLog.Row(moment: Rational(i, 4), bar: 1, kind: .note(staff: "", midi: 60),
                          origin: TimingLog.Row.Origin(file: "/score.ly", line: line, character: 5))
        }
        let timeline = PerformanceTimeline(log: TimingLog(rows: rows), pages: [legend, music])
        XCTAssertEqual(timeline.cards.count, 1)
        XCTAssertEqual(timeline.cards.first?.page, 1)
        XCTAssertEqual(timeline.cards.first?.band, 10...34)
        XCTAssertEqual(timeline.entries.map(\.card), [0])
        XCTAssertEqual(timeline.entries.first?.seconds, 0)
    }
}

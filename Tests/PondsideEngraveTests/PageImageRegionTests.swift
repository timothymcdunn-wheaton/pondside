import XCTest
import PondsideCore
@testable import PondsideEngrave

final class PageImageRegionTests: XCTestCase {
    private func line(_ x0: Double, _ x1: Double, _ y: Double) -> Graphic {
        Graphic(content: .path(VectorPath([.move(Point(x0, y)), .line(Point(x1, y))]),
                               fill: nil, stroke: .black, style: StrokeStyle(width: 0.1)),
                bounds: Rect(x: x0, y: y, width: x1 - x0, height: 0))
    }

    /// Staves one space apart (lines at top…top+4), 100 × 140 units on A4.
    private func page(staffTops: [Double]) -> EngravedPage {
        EngravedPage(widthMM: 210, heightMM: 297, viewBox: Rect(x: 0, y: 0, width: 100, height: 140),
                     graphics: staffTops.flatMap { top in (0..<5).map { line(5, 95, top + Double($0)) } })
    }

    func testWholePageAndOneSystemSplitHalfwayToTheNeighbours() throws {
        let p = page(staffTops: [10, 40, 70])
        let whole = try PageImageRegion.crop(page: 0, system: nil, pages: [p])
        XCTAssertEqual(whole.rect, p.viewBox)
        let middle = try PageImageRegion.crop(page: 0, system: 1, pages: [p])
        XCTAssertEqual(middle.system, 1)
        XCTAssertEqual(middle.rect, Rect(x: 0, y: 27, width: 100, height: 30))   // (14+40)/2 … (44+70)/2
        let first = try PageImageRegion.crop(page: 0, system: 0, pages: [p])
        XCTAssertEqual(first.rect.y, 7)                                          // 3 spaces above the top line
    }

    func testOutOfRangePageOrSystemIsAnError() {
        let p = page(staffTops: [10])
        XCTAssertThrowsError(try PageImageRegion.crop(page: 2, system: nil, pages: [p])) {
            XCTAssertEqual($0 as? PageImageRegion.Failure, .noPage(2, count: 1))
        }
        XCTAssertThrowsError(try PageImageRegion.crop(page: 0, system: 3, pages: [p])) {
            XCTAssertEqual($0 as? PageImageRegion.Failure, .noSystem(3, page: 0, count: 1))
        }
    }

    func testMarkedSectionIsWidenedAndClampedToThePage() throws {
        let p = page(staffTops: [10])
        let section = try XCTUnwrap(GraphicSection.make(pages: [p], from: (0, Point(20, 12)), to: (0, Point(60, 12)), link: nil))
        let crops = PageImageRegion.crops(section: section, pages: [p])
        XCTAssertEqual(crops.count, 1)
        let rect = crops[0].rect
        XCTAssertEqual(crops[0].page, 0)
        XCTAssertEqual(crops[0].system, 0)
        XCTAssertLessThanOrEqual(rect.x, 20 - 12 + 0.001)
        XCTAssertGreaterThanOrEqual(rect.x, 0)
        XCTAssertGreaterThanOrEqual(rect.x + rect.width, 60)
        XCTAssertLessThanOrEqual(rect.x + rect.width, 100)
        XCTAssertLessThanOrEqual(rect.y, 10)
        XCTAssertGreaterThanOrEqual(rect.y + rect.height, 14)
    }

    func testScaleFollowsDPIAndCapsTheLongerEdge() {
        let p = page(staffTops: [10])
        // 100 units across 210 mm: 200 dpi is 200 / 25.4 × 2.1 px per unit.
        let s = PageImageRegion.scale(for: Rect(x: 0, y: 0, width: 50, height: 10), page: p, dpi: 200, maxPixels: 2000)
        XCTAssertEqual(s, 200 / 25.4 * 2.1, accuracy: 1e-9)
        let capped = PageImageRegion.scale(for: p.viewBox, page: p, dpi: 400, maxPixels: 2000)
        XCTAssertEqual(capped * 140, 2000, accuracy: 1e-9)
    }
}

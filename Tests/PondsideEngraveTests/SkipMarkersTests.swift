import Foundation
import XCTest
@testable import PondsideCore
@testable import PondsideEngrave

/// Skips get a marker on the canvas: at their onset, on their voice's
/// staff, linked to their `s`, hidden until hovered and each its own
/// element.
final class SkipMarkersTests: XCTestCase {
    func testSkipMarkersAreTheirOwnHiddenGroups() {
        let hiddenNote = Graphic(content: .path(VectorPath([.move(Point(0, 0)), .line(Point(1, 0))]), fill: .hiddenMarker, stroke: nil, style: StrokeStyle(width: 0.1)),
                                 bounds: Rect(x: 0, y: 0, width: 1, height: 1))
        func skip(_ x: Double) -> Graphic {
            Graphic(content: .path(VectorPath([.move(Point(x, 0)), .line(Point(x, 4))]), fill: nil, stroke: .skipMarker, style: StrokeStyle(width: 0.1)),
                    bounds: Rect(x: x, y: 0, width: 1.2, height: 4),
                    link: PointAndClickLocation(path: "a.ly", line: 1, character: Int(x), column: Int(x) + 1))
        }
        let page = EngravedPage(widthMM: 210, heightMM: 297, viewBox: Rect(x: 0, y: 0, width: 100, height: 100),
                                graphics: [hiddenNote, skip(0.5), skip(1.9)])
        XCTAssertTrue(skip(0).isHidden)
        XCTAssertTrue(skip(0).isSkipMarker)
        XCTAssertFalse(hiddenNote.isSkipMarker)
        // Touching markers stay apart, and apart from the hidden note they overlap.
        XCTAssertEqual(page.hiddenGroups.count, 3)
        XCTAssertEqual(page.hiddenGroups.filter { $0.graphics.count == 1 && $0.graphics[0].isSkipMarker }.count, 2)
    }

    func testEverySkipIsPlacedOnItsStaffAtItsOnset() async throws {
        let installs = await ToolchainDetector().detectLilyPond()
        guard let chosen = ToolchainDetector.select(from: installs, for: nil) else {
            throw XCTSkip("LilyPond not installed")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-skips-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let text = """
        \\version "2.24.0"
        \\score {
          <<
            \\new Staff { c'4 d' e' f' | g'1 | s1*0 a'2 b' }
            \\new Staff << { c''4 d'' e'' f'' | g''1 | a''1 } \\\\ { s4 s4 a'2 | s1 | s1 } >>
          >>
          \\layout { }
        }
        """
        let file = dir.appendingPathComponent("score.ly")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let result = try await LilyPondEngraver(installation: chosen).engrave(file, purpose: .canvas, outputDirectory: dir.appendingPathComponent("out"))
        XCTAssertTrue(result.succeeded, result.log)
        let pages = result.pages()
        let tree = SyntaxTree(text)
        let fileIndex: (String) -> Int? = { $0.hasSuffix("score.ly") ? 0 : nil }
        let map = MomentMap(trees: [tree], pages: pages, fileIndex: fileIndex)
        let markers = SkipMarkers.markers(pages: pages, trees: [tree], map: map, fileIndex: fileIndex)
        let all = markers.flatMap { $0 }

        let source = SourceText(text)
        let skips = tree.events.filter { $0.kind == .spacer }
        XCTAssertEqual(skips.count, 5)
        XCTAssertEqual(all.count, skips.count, "every skip has a marker")
        let positions = Set(skips.map { source.position(of: text.utf8.index(text.startIndex, offsetBy: $0.range.lowerBound)) })
        XCTAssertEqual(Set(all.compactMap(\.link?.position)), positions, "each linked to its own s")
        XCTAssertTrue(all.allSatisfy(\.isSkipMarker))

        let page = try XCTUnwrap(pages.first)
        let staves = page.staves.sorted { $0.top < $1.top }
        XCTAssertEqual(staves.count, 2)
        func marker(_ needle: String, occurrence: Int = 0) throws -> Graphic {
            var from = text.startIndex
            var found: Range<String.Index>?
            for _ in 0...occurrence {
                found = try XCTUnwrap(text.range(of: needle, range: from..<text.endIndex))
                from = found!.upperBound
            }
            let at = source.position(of: found!.lowerBound)
            return try XCTUnwrap(all.first { $0.link?.position == at })
        }
        // `s1*0` in the upper staff, the lower voice's skips in the lower staff.
        let zero = try marker("s1*0")
        XCTAssertTrue(zero.bounds.minY < staves[0].bottom && staves[0].top < zero.bounds.maxY)
        let first = try marker("s4 s4"), second = try marker("s4 a'2")
        for m in [first, second] {
            XCTAssertTrue(m.bounds.minY < staves[1].bottom && staves[1].top < m.bounds.maxY)
            XCTAssertFalse(m.bounds.minY < staves[0].bottom && staves[0].top < m.bounds.maxY)
        }
        // At the onsets: the second skip under the lower staff's second note.
        let dAt = source.position(of: try XCTUnwrap(text.range(of: "d'' e''")).lowerBound)
        let d = try XCTUnwrap(EngravedPage.notehead(among: page.linkedGraphics(at: dAt), space: staves[1].space))
        XCTAssertLessThan(first.bounds.minX, second.bounds.minX)
        XCTAssertTrue(second.bounds.minX <= d.bounds.maxX && d.bounds.minX <= second.bounds.maxX, "\(second.bounds) vs \(d.bounds)")
        // Visible music wins a click; the bare staff by a skip finds the skip.
        let c = Point(second.bounds.midX, second.bounds.midY)
        let marked = EngravedPage(widthMM: page.widthMM, heightMM: page.heightMM, viewBox: page.viewBox, graphics: page.graphics + all)
        XCTAssertEqual(marked.hitTest(Point(d.bounds.midX, d.bounds.midY))?.link?.position, dAt)
        XCTAssertNotNil(marked.hitTest(c))
        let bare = Point(first.bounds.midX, staves[1].top + staves[1].space / 2)
        XCTAssertEqual(marked.hitTest(bare)?.link?.position, first.link?.position)
    }
}

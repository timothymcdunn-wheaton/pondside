import Foundation
import XCTest
import PondsideCore
import PondsideTiming
@testable import PondsideEngrave

/// Page-range engraving (PageRanges, DESIGN.md §5): the plan, its checks,
/// and LilyPond's pages, which must draw what a full compile draws.
final class PageRangesTests: XCTestCase {
    func r(_ n: Int, _ d: Int = 1) -> Rational { Rational(n, d) }

    // MARK: The plan

    func testLayoutRowsAreRead() throws {
        let log = """
        Drawing systems...
        PONDSIDE-LAYOUT\tspan\t1/2\t3
        PONDSIDE-LAYOUT\tpage\t1\t-
        PONDSIDE-LAYOUT\tpage\t2\t0
        PONDSIDE-LAYOUT\tpage\t3\t9/4
        PONDSIDE-LAYOUT\tspan\t2\t2
        """
        let layout = try XCTUnwrap(PageLayout(parsing: log))
        XCTAssertEqual(layout.pageStarts, [nil, r(0), r(9, 4)])
        XCTAssertEqual(layout.spans, [.init(from: r(1, 2), to: r(3))], "an empty span says nothing")
        XCTAssertNil(PageLayout(parsing: "no rows"))
        XCTAssertNil(PageLayout(parsing: "PONDSIDE-LAYOUT\tpage\t2\t0"), "a missing page makes the layout unknown")
    }

    func testEachPageIsItsOwnJobUntilASpannerCrossesABreak() throws {
        // pages at 0, 4, 8, 12; steps every whole note
        let moments = (0..<16).map { r($0) }
        var layout = PageLayout(pageStarts: [r(0), r(4), r(8), r(12)])
        var jobs = try XCTUnwrap(PageRanges.plan(layout, moments: moments, workers: 4))
        XCTAssertEqual(jobs.map(\.keep), [0...0, 1...1, 2...2, 3...3])
        XCTAssertEqual(jobs[0].from, .zero)
        XCTAssertEqual(jobs[0].to, r(4), "through the next page's first moment, so the last system ends as it does")
        XCTAssertEqual(jobs[2].from, r(7), "from the step before the page: what LilyPond does at its first step lands on a page thrown away")
        XCTAssertEqual(jobs[2].firstPage, 2, "that step is on page 2")
        XCTAssertNil(jobs[3].to)

        // A slur from page 2 to page 3: those pages are typeset together.
        layout.spans = [.init(from: r(6), to: r(9))]
        jobs = try XCTUnwrap(PageRanges.plan(layout, moments: moments, workers: 4))
        XCTAssertEqual(jobs.map(\.keep), [0...0, 1...2, 3...3])
        XCTAssertEqual(jobs[1].from, r(3))

        // Fewer workers: the cheapest neighbours merge.
        jobs = try XCTUnwrap(PageRanges.plan(layout, moments: moments, workers: 2))
        XCTAssertEqual(jobs.count, 2)
        XCTAssertEqual(jobs.flatMap { Array($0.keep) }, [0, 1, 2, 3])

        XCTAssertNil(PageRanges.plan(layout, moments: moments, workers: 1), "one job for all of it is a full compile")
    }

    func testTheFirstStepIsOneNoSpannerCrosses() throws {
        let moments = (0..<16).map { r($0) }
        // A hairpin ending where page 3 starts (at its barline): starting at
        // 7 would cut it; 6 doesn't, and is still on page 2.
        let layout = PageLayout(pageStarts: [r(0), r(4), r(8), r(12)], spans: [.init(from: r(6), to: r(8))])
        let jobs = try XCTUnwrap(PageRanges.plan(layout, moments: moments, workers: 4))
        XCTAssertEqual(jobs.map(\.keep), [0...0, 1...1, 2...2, 3...3])
        XCTAssertEqual(jobs[2].from, r(6))
    }

    func testOnlyPagesFromTheEditOnAreEngraved() throws {
        let moments = (0..<16).map { r($0) }
        let layout = PageLayout(pageStarts: [nil, r(0), r(4), r(8), r(12), nil])
        var jobs = try XCTUnwrap(PageRanges.plan(layout, moments: moments, workers: 4, dirtyFrom: 3))
        XCTAssertEqual(jobs.map(\.keep), [3...3, 4...5], "the last job brings the pages after the music")
        jobs = try XCTUnwrap(PageRanges.plan(layout, moments: moments, workers: 4, dirtyFrom: 0))
        XCTAssertEqual(jobs.first?.keep, 0...1, "a changed cover: the first job brings the pages before the music")
        XCTAssertEqual(jobs.first?.from, .zero)
        jobs = try XCTUnwrap(PageRanges.plan(layout, moments: moments, workers: 4, dirtyFrom: 5))
        XCTAssertEqual(jobs.map(\.keep), [4...5])
    }

    func testLayoutsThatCantBeSplit() {
        let moments = (0..<16).map { r($0) }
        XCTAssertNil(PageRanges.plan(PageLayout(pageStarts: [nil, nil]), moments: moments, workers: 4))
        XCTAssertNil(PageRanges.plan(PageLayout(pageStarts: [r(0), nil, r(4)]), moments: moments, workers: 4),
                     "a page without music between music pages")
        XCTAssertNil(PageRanges.plan(PageLayout(pageStarts: [r(0), r(4), r(4)]), moments: moments, workers: 4))
    }

    func testARunIsCheckedAgainstTheLayout() {
        let layout = PageLayout(pageStarts: [r(0), r(4), r(8), r(12)])
        let job = PageRangeJob(keep: 1...1, from: r(3), to: r(8), firstPage: 1)
        XCTAssertTrue(PageRanges.matches(job, output: PageLayout(pageStarts: [r(3), r(4), r(8), nil]), expected: layout))
        XCTAssertFalse(PageRanges.matches(job, output: PageLayout(pageStarts: [r(3), r(5), r(8)]), expected: layout),
                       "an edit moved the page's break")
        XCTAssertFalse(PageRanges.matches(job, output: PageLayout(pageStarts: [r(3), r(4), r(9)]), expected: layout),
                       "the page ends elsewhere")
    }

    // MARK: Edits

    func testTheFirstPageAnEditChanges() {
        let old = "a b c\nd e f\ng h i\n"
        // a, b on page 0; d, e on page 1; g, h on page 2
        let links: [[SourcePosition]] = [[.init(line: 1, character: 0), .init(line: 1, character: 2)],
                                         [.init(line: 2, character: 0), .init(line: 2, character: 2)],
                                         [.init(line: 3, character: 0), .init(line: 3, character: 2)]]
        XCTAssertEqual(PageRanges.firstChangedPage(old: old, new: "a b c\nd e f\ng hh i\n", links: links), 2)
        XCTAssertEqual(PageRanges.firstChangedPage(old: old, new: "a b c\nd x f\ng h i\n", links: links), 1,
                       "between d (page 1) and g (page 2)")
        XCTAssertEqual(PageRanges.firstChangedPage(old: old, new: "a b cc\nd e f\ng h i\n", links: links), 0)
        XCTAssertNil(PageRanges.firstChangedPage(old: old, new: "x a b c\nd e f\ng h i\n", links: links),
                     "nothing linked before the edit: a definition at the top can change any page")
        XCTAssertEqual(PageRanges.firstChangedPage(old: old, new: old + "j\n", links: links), 2, "at the end: the page of the music before")
        XCTAssertNil(PageRanges.firstChangedPage(old: old, new: old, links: links))
    }

    func testKeptPagesLinksMoveWithTheText() throws {
        let old = "{ c4 d e f }\n{ g a }\n"
        let new = "{ c4 dis e f }\n{ g a }\n"
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("moving-\(UUID().uuidString).ly").path
        func graphic(_ line: Int, _ ch: Int) -> Graphic {
            Graphic(content: .path(VectorPath(), fill: nil, stroke: nil, style: StrokeStyle(width: 0.1)),
                    bounds: Rect(x: 0, y: 0, width: 1, height: 1),
                    link: PointAndClickLocation(path: path, line: line, character: ch, column: ch + 1))
        }
        let page = EngravedPage(widthMM: 100, heightMM: 100, viewBox: Rect(x: 0, y: 0, width: 10, height: 10),
                                graphics: [graphic(1, 2), graphic(1, 7), graphic(2, 2)])
        let moved = LinkMover(changes: [(path, old, new)]).move([page])[0]
        XCTAssertEqual(moved.graphics.compactMap(\.link).map(\.description),
                       ["\(path):1:2", "\(path):1:9", "\(path):2:2"])
        XCTAssertEqual(moved.graphics[1].link?.column, 10)
        XCTAssertEqual(moved.linkedGraphics(at: SourcePosition(line: 1, character: 9)).count, 1, "the page's index is rebuilt")
    }

    // MARK: Comparing pages

    func testPagesDrawingTheSameAreTheSame() {
        let a = Array("<svg>\n<g transform=\"translate(1.0000, 2.0000)\">\n<path d=\"M1 2\"/>\n</g>\n<rect x=\"1.8052\"/>\n</svg>".utf8)
        let reordered = Array("<svg>\n<rect x=\"1.8053\"/>\n<g transform=\"translate(1.0000, 2.0000)\">\n<path d=\"M1 2\"/>\n</g>\n</svg>".utf8)
        let moved = Array("<svg>\n<rect x=\"1.8052\"/>\n<g transform=\"translate(1.0000, 2.0100)\">\n<path d=\"M1 2\"/>\n</g>\n</svg>".utf8)
        XCTAssertTrue(PageEquivalence.same(a, reordered), "element order and the last digit don't show")
        XCTAssertFalse(PageEquivalence.same(a, moved))
        XCTAssertFalse(PageEquivalence.same(a, Array("<svg>\n<rect x=\"1.8052\"/>\n</svg>".utf8)))
        let linked = Array("<svg>\n<a xlink:href=\"textedit:///s.ly:3:4:5\">\n<rect x=\"1\"/>\n</a>\n</svg>".utf8)
        let relinked = Array("<svg>\n<a xlink:href=\"textedit:///s.ly:4:4:5\">\n<rect x=\"1\"/>\n</a>\n</svg>".utf8)
        XCTAssertTrue(PageEquivalence.same(linked, relinked), "a kept page's links point at older text")
    }

    // MARK: LilyPond

    func lilypond() async throws -> LilyPondInstallation {
        let installs = await ToolchainDetector().detectLilyPond()
        guard let lily = ToolchainDetector.select(from: installs, for: nil) else { throw XCTSkip("LilyPond not installed") }
        guard lily.version >= LilyPondVersion(2, 26, 0) else { throw XCTSkip("page ranges need LilyPond 2.26") }
        return lily
    }

    func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-ranges-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    /// A cover and a legend with an example (book parts, as Score Setup
    /// writes them), three pages of fixed breaks with a slur over the second
    /// break, a closing markup, a title, page numbers, instrument names that
    /// shorten after the first system, and a score for MIDI only.
    static let score = """
    \\version "2.26.0"
    \\header { title = "Ranges" composer = "Test" tagline = ##f }
    \\paper { #(set-paper-size "a6") print-page-number = ##t print-first-page-number = ##f }
    \\bookpart {
      \\paper { print-page-number = ##f bookTitleMarkup = \\markup \\fill-line { \\fromproperty #'header:title } }
      \\markup \\null
    }
    \\bookpart {
      \\paper { bookTitleMarkup = ##f }
      \\markup \\column { "Legend" \\score { { c'4\\( d'\\) e'2 } \\layout { } } }
    }
    music = \\relative c'' {
      \\tempo 4 = 60
      c4( d e f | g1) \\break
      a4\\< b c d | e1\\! \\pageBreak
      f,4 g( a b | c1 \\pageBreak
      d4 e) f g | \\clef bass c,,,1 \\break
      d4\\> e f g | a1\\! \\bar "|."
    }
    \\score {
      \\new Staff \\with { instrumentName = "Flute" shortInstrumentName = "Fl." } \\music
      \\layout { }
    }
    \\markup \\fill-line { "" "SDG" }
    \\score { \\music \\midi { } }

    """

    func testRangesDrawWhatAFullCompileDraws() async throws {
        let lily = try await lilypond()
        let dir = try temp()
        let source = dir.appendingPathComponent("score.ly")
        try Self.score.write(to: source, atomically: true, encoding: .utf8)
        let full = try await LilyPondEngraver(installation: lily).engrave(source, purpose: .canvas,
                                                                         outputDirectory: dir.appendingPathComponent("full"))
        XCTAssertTrue(full.succeeded, full.log)
        let layout = try XCTUnwrap(full.layout, full.log)
        XCTAssertEqual(layout.pageStarts.count, full.outputFiles.count)
        XCTAssertEqual(layout.pageStarts.map { $0?.description ?? "-" }, ["-", "-", "0", "4", "6"])
        let moments = Array(Set(full.timing.rows.map(\.moment))).sorted()

        let jobs = try XCTUnwrap(PageRanges.plan(layout, moments: moments, workers: 4))
        XCTAssertEqual(jobs.map(\.keep), [0...2, 3...4], "the slur over the last break keeps the last two pages together")
        let daemons = jobs.map { _ in LilyPondDaemon(installation: lily) }
        defer { Task { for d in daemons { await d.stop() } } }
        let run = await PageRangeEngraving.run(jobs, source: source, layout: layout, daemons: daemons,
                                               outputDirectory: dir.appendingPathComponent("ranges"))
        let result = try XCTUnwrap(run, "every run laid its pages out as the full compile did")
        XCTAssertEqual(result.pages.keys.sorted(), [0, 1, 2, 3, 4])
        for (i, file) in full.outputFiles.enumerated() {
            let whole = try [UInt8](Data(contentsOf: file))
            XCTAssertTrue(PageEquivalence.same([UInt8](try XCTUnwrap(result.pages[i])), whole), "page \(i + 1)")
        }
        XCTAssertEqual(result.result.timing.rows.count, full.timing.rows.count, "every run interprets all of the music")
        XCTAssertTrue(result.result.errors.isEmpty, result.result.log)

        // Only the last pages, as after an edit there.
        let tail = try XCTUnwrap(PageRanges.plan(layout, moments: moments, workers: 4, dirtyFrom: 4))
        XCTAssertEqual(tail.map(\.keep), [4...4])
        XCTAssertEqual(tail[0].from, Rational(17, 4), "from the slur's first note, on page 4: no spanner is cut there")
        let tailRun = await PageRangeEngraving.run(tail, source: source, layout: layout, daemons: daemons,
                                                   outputDirectory: dir.appendingPathComponent("tail"))
        let again = try XCTUnwrap(tailRun)
        for i in 4...4 {
            XCTAssertTrue(PageEquivalence.same([UInt8](try XCTUnwrap(again.pages[i])),
                                               try [UInt8](Data(contentsOf: full.outputFiles[i]))), "page \(i + 1)")
        }

        // A layout the score no longer has (an edit moved a break): refused.
        var moved = layout
        moved.pageStarts[4] = Rational(5)
        let refused = await PageRangeEngraving.run(tail, source: source, layout: moved, daemons: daemons,
                                                   outputDirectory: dir.appendingPathComponent("moved"))
        XCTAssertNil(refused)
    }
}

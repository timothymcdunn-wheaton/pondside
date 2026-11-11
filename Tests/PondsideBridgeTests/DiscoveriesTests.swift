import Foundation
import XCTest
@testable import PondsideBridge

final class DiscoveriesTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("discoveries-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("PONDSIDE_DISCOVERIES", dir.appendingPathComponent("Global.md").path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("PONDSIDE_DISCOVERIES")
        try? FileManager.default.removeItem(at: dir)
    }

    func testWritingReplacesByTitleKeepsThePreambleAndRemovesOnEmptyText() throws {
        let url = Discoveries.projectURL(folder: dir)
        try Discoveries.write(.init(title: "Collections take no time", role: "graphics", tags: ["lilypond"], text: "one"), to: url, scope: .project)
        var text = try String(contentsOf: url, encoding: .utf8)
        text = text.replacingOccurrences(of: "edit or delete freely.", with: "edit or delete freely. My own words.")
        try text.write(to: url, atomically: true, encoding: .utf8)
        let again = try Discoveries.write(.init(title: "collections take no time", text: "two"), to: url, scope: .project)
        XCTAssertTrue(again.replaced)
        let entries = Discoveries.load(url)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].text, "two")
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("My own words."))
        XCTAssertTrue(try Discoveries.write(.init(title: "Collections take no time", text: ""), to: url, scope: .project).removed)
        XCTAssertTrue(Discoveries.load(url).isEmpty)
    }

    func testAnEntryRoundTripsAndSearchRanksTheTitleFirst() throws {
        let e = Discoveries.Entry(title: "Pfx tails are cut when the Pdef stops", role: "patch",
                                  tags: ["supercollider", "pfx"], date: "2026-11-11", text: "Use Pfxb.\n\n`x = 1;`")
        let other = Discoveries.Entry(title: "Reverb level", role: "patch", tags: [], date: "2026-11-11", text: "the tails are long")
        let parsed = Discoveries.parse("# head\n\n" + e.markdown + "\n" + other.markdown)
        XCTAssertEqual(parsed, [e, other])
        let hits = Discoveries.search(parsed, query: "pfx tail")
        XCTAssertEqual(hits.first?.entry.title, e.title)
        XCTAssertTrue(Discoveries.search(parsed, query: "pfx", role: "graphics").isEmpty, "a patch entry isn't the score agent's")
    }

    func testANewEntryCloseToAnOldOneSaysSo() throws {
        let url = Discoveries.globalURL
        try Discoveries.write(.init(title: "Pfx tails are cut when the Pdef stops", tags: ["pfx"], text: "a"), to: url, scope: .global)
        let result = try Discoveries.write(.init(title: "Pfx tail cut off", tags: ["pfx"], text: "b"), to: url, scope: .global)
        XCTAssertEqual(result.similar, ["Pfx tails are cut when the Pdef stops"])
    }

    func testTheContextCarriesTheProjectsEntriesForTheRoleAndPointsToTheGlobalFile() throws {
        let url = Discoveries.projectURL(folder: dir)
        try Discoveries.write(.init(title: "For the score", role: "graphics", text: "g"), to: url, scope: .project)
        try Discoveries.write(.init(title: "For the patch", role: "patch", text: "p"), to: url, scope: .project)
        try Discoveries.write(.init(title: "For both", role: "any", text: "b"), to: url, scope: .project)
        try Discoveries.write(.init(title: "Guile gotcha", role: "graphics", tags: ["guile"], text: "x"),
                              to: Discoveries.globalURL, scope: .global)
        let ctx = Discoveries.context(folder: dir, role: "graphics")
        let entries = ctx["project"]?["entries"]?.array?.compactMap(\.string) ?? []
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries.contains { $0.contains("For the score") } && entries.contains { $0.contains("For both") })
        XCTAssertEqual(ctx["global"]?["entries"]?.number, 1)
        XCTAssertEqual(ctx["global"]?["tags"]?.array?.first?.string, "guile")
        XCTAssertTrue(Discoveries.relevant(to: "the guile gotcha again", role: "graphics").contains("Guile gotcha"))
        XCTAssertEqual(Discoveries.relevant(to: "guile", role: "patch"), "")
    }
}

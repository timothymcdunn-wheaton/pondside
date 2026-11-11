import XCTest
@testable import PondsideEngrave

final class DiagnosticNavigationTests: XCTestCase {
    typealias Location = DiagnosticNavigation.Location

    func testNextVisitsEveryFileBeforeWrapping() {
        let locations = [Location(file: 0, offset: 4), Location(file: 0, offset: 20),
                         Location(file: 1, offset: 0), Location(file: 2, offset: 10)]
        for index in locations.indices {
            XCTAssertEqual(DiagnosticNavigation.target(in: locations, from: locations[index]), (index + 1) % locations.count)
            XCTAssertEqual(DiagnosticNavigation.target(in: locations, from: locations[index], backwards: true),
                           (index + locations.count - 1) % locations.count)
        }
    }

    func testCaretBetweenErrorsAndInFileWithoutErrors() {
        let locations = [Location(file: 0, offset: 4), Location(file: 0, offset: 20), Location(file: 2, offset: 10)]
        XCTAssertEqual(DiagnosticNavigation.target(in: locations, from: Location(file: 0, offset: 12)), 1)
        XCTAssertEqual(DiagnosticNavigation.target(in: locations, from: Location(file: 0, offset: 12), backwards: true), 0)
        XCTAssertEqual(DiagnosticNavigation.target(in: locations, from: Location(file: 1, offset: 100)), 2)
        XCTAssertEqual(DiagnosticNavigation.target(in: locations, from: Location(file: 1, offset: 0), backwards: true), 1)
    }

    func testEmptyAndSingleError() {
        XCTAssertNil(DiagnosticNavigation.target(in: [], from: Location(file: 0, offset: 0)))
        let only = Location(file: 0, offset: 0)
        XCTAssertEqual(DiagnosticNavigation.target(in: [only], from: only), 0)
        XCTAssertEqual(DiagnosticNavigation.target(in: [only], from: only, backwards: true), 0)
    }
}

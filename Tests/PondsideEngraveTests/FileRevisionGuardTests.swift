import Foundation
import XCTest
import PondsideCore
import PondsideEngrave

final class FileRevisionGuardTests: XCTestCase {
    func testStaleSaveAndCompetingWriterLeaveCurrentTextAlone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-revision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("patch.scd")
        try Data("newer".utf8).write(to: file)
        XCTAssertThrowsError(try FileRevisionGuard.write("stale", to: file, expected: ContentHash("older")))
        try FileRevisionGuard.withLocks(for: [file]) {
            XCTAssertThrowsError(try FileRevisionGuard.write("competing", to: file, expected: ContentHash("newer")))
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "newer")
        try FileRevisionGuard.write("accepted", to: file, expected: ContentHash("newer"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "accepted")
    }

    func testNewFileNeverReplacesAnExistingFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-revision-\(UUID().uuidString).scd")
        defer { try? FileManager.default.removeItem(at: file) }
        try FileRevisionGuard.write("first", to: file, expected: nil)
        XCTAssertThrowsError(try FileRevisionGuard.write("second", to: file, expected: nil))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first")
    }

    func testChangeInPrewriteCallbackIsNotOverwritten() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-revision-\(UUID().uuidString).ly")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("original".utf8).write(to: file)
        XCTAssertThrowsError(try ProjectSourceTransaction.replace(expected: [file: ContentHash("original")], replacements: [file: "planned"], willWrite: { _, _ in
            try? Data("external".utf8).write(to: file)
        }))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external")
    }
}

import Foundation
import XCTest
import PondsideCore
@testable import PondsideEngrave

final class SCSignatureWorkerTests: XCTestCase {
    func testDependencyCacheTracksChangesDeletionAndConflicts() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let score = folder.appendingPathComponent("score.ly")
        let active = folder.appendingPathComponent("main.scd")
        let module = folder.appendingPathComponent("dependency.scd")
        let duplicate = folder.appendingPathComponent("duplicate.scd")
        try "~play = { |staleOnDisk| };".write(to: active, atomically: true, encoding: .utf8)
        try "~play = { |freq = 440| };".write(to: module, atomically: true, encoding: .utf8)
        let worker = SCSignatureWorker()
        func hint(_ text: String = "~play.(") async -> String? {
            await worker.signature(text: text, caret: text.utf16.count, library: .init(), score: score, file: active)
        }
        let first = await hint()
        XCTAssertEqual(first, "~play.(‹freq: 440›)")
        // A size change invalidates even a filesystem with coarse timestamps.
        try "~play = { |frequency = 220| };".write(to: module, atomically: true, encoding: .utf8)
        let changed = await hint()
        XCTAssertEqual(changed, "~play.(‹frequency: 220›)")
        let draft = await hint("~play = { |unsaved| }; ~play.(")
        XCTAssertEqual(draft, "~play.(‹unsaved›)")
        try "~play = { |conflicting| };".write(to: duplicate, atomically: true, encoding: .utf8)
        let ambiguous = await hint()
        XCTAssertNil(ambiguous)
        try FileManager.default.removeItem(at: duplicate)
        try FileManager.default.removeItem(at: module)
        let deleted = await hint()
        XCTAssertNil(deleted)
    }
}

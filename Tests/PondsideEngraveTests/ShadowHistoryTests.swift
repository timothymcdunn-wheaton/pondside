import Foundation
import XCTest
@testable import PondsideEngrave

final class ShadowHistoryTests: XCTestCase {
    func testCheckpointsStayOutOfTheProject() async throws {
        guard ShadowHistory.findGit() != nil else { throw XCTSkip("git not installed") }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-history-\(UUID().uuidString)")
        let project = base.appendingPathComponent("piece"), store = base.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let score = project.appendingPathComponent("score.ly")
        try "{ c'1 }\n".write(to: score, atomically: true, encoding: .utf8)
        let history = ShadowHistory(score: score, root: store)

        let first = try await history.checkpoint([score])
        XCTAssertTrue(first)
        let unchanged = try await history.checkpoint([score])
        XCTAssertFalse(unchanged, "nothing changed, no checkpoint")
        try "{ d'1 }\n".write(to: score, atomically: true, encoding: .utf8)
        let second = try await history.checkpoint([score], message: "edit")
        XCTAssertTrue(second)

        let checkpoints = try await history.checkpoints()
        XCTAssertEqual(checkpoints.count, 2)
        let old = try await history.text(of: score, at: checkpoints[1].revision)
        XCTAssertEqual(old, "{ c'1 }\n")
        // The project folder holds only the score: no .git, no .pondside.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: project.path), ["score.ly"])
    }
}

final class ProjectCheckpointTests: XCTestCase {
    func testSnapshotsAuthoredTextAndTracksDeletionWithoutGeneratedOrBinaryFiles() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-project-history-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project"), store = base.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        func write(_ path: String, _ text: String) throws {
            let url = project.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let authored = ["score.ly", "unlinked.ily", "front-matter.ily", "patch/score.scd", "patch/dependencies/custom.scd",
                        "notes.md", "settings.json", "pondside-discoveries.md", "art.svg", "instrument.sfz"]
        for path in authored { try write(path, "authored text\n") }
        let excluded = ["pondside.toml", ".mcp.json", "opencode.json", ".codex/config.toml", "lexicon.ily",
                        "pondside-graphics.ily", "cues.json", "patch/score.patch.md", "patch/dependencies/pondside.scd",
                        "patch/dependencies/sc-lexicon.scd", "renders/result.txt", "generated/result.scd",
                        "Pondside/Deployments/player.swift", ".git/config", "take.wav", "score.pdf", "score-1.svg",
                        "generated-source.scd"]
        for path in excluded { try write(path, path == "generated-source.scd" ? "// Automatically generated\n" : "excluded text\n") }
        try Data([0, 1, 2, 3]).write(to: project.appendingPathComponent("binary.txt"))
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("linked.scd"), withDestinationURL: base.appendingPathComponent("outside.scd"))
        let history = ShadowHistory(score: project.appendingPathComponent("score.ly"), root: store)
        let created = try await history.checkpointProject()
        XCTAssertTrue(created)
        let saved = try await history.files(at: "HEAD")
        XCTAssertEqual(Set(saved), Set(authored))
        let unchanged = try await history.checkpointProject()
        XCTAssertFalse(unchanged)
        try write("patch/score.scd", "updated patch\n")
        try FileManager.default.moveItem(at: project.appendingPathComponent("notes.md"), to: project.appendingPathComponent("renamed.md"))
        let changed = try await history.checkpointProject()
        XCTAssertTrue(changed)
        let paths = try await history.files(at: "HEAD")
        XCTAssertTrue(paths.contains("renamed.md"))
        XCTAssertFalse(paths.contains("notes.md"))
        let old = try await history.text(of: project.appendingPathComponent("notes.md"), at: "HEAD~1")
        XCTAssertEqual(old, "authored text\n")
        let diff = try await history.diff(from: "HEAD~1", to: "HEAD", file: project.appendingPathComponent("patch/score.scd"))
        XCTAssertTrue(diff.contains("+updated patch"))
        // Becoming binary removes the file from future snapshots, not disk.
        try Data([0, 1]).write(to: project.appendingPathComponent("settings.json"))
        try await history.checkpointProject()
        let filtered = try await history.files(at: "HEAD")
        XCTAssertFalse(filtered.contains("settings.json"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.appendingPathComponent("settings.json").path))
    }

    func testConcurrentWritersAndLegacyGeneratedFiles() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-project-history-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project"), store = base.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let score = project.appendingPathComponent("score.ly"), generated = project.appendingPathComponent("lexicon.ily")
        try Data("{ c'1 }".utf8).write(to: score)
        try Data("generated".utf8).write(to: generated)
        let history = ShadowHistory(score: score, root: store)
        try await history.checkpoint([score, generated], message: "legacy")
        let legacy = try await history.resolveRevision("HEAD")
        let made = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<5 { group.addTask { try await history.checkpointProject() } }
            var count = 0
            for try await changed in group { if changed { count += 1 } }
            return count
        }
        XCTAssertEqual(made, 1)
        let current = try await history.files(at: "HEAD")
        XCTAssertEqual(current, ["score.ly"])
        let old = try await history.files(at: legacy)
        XCTAssertTrue(old.contains("lexicon.ily"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: generated.path))
    }

    func testTextDetection() {
        XCTAssertTrue(ProjectHistoryFiles.isAuthoredText(Data("notes\nwith\ttabs".utf8)))
        XCTAssertTrue(ProjectHistoryFiles.isAuthoredText("notes".data(using: .utf16)!))
        XCTAssertFalse(ProjectHistoryFiles.isAuthoredText(Data([0xff, 0x12, 0x99])))
        XCTAssertFalse(ProjectHistoryFiles.isAuthoredText(Data([0x41, 0, 0x42])))
    }
}

import Foundation
import XCTest
@testable import PondsideBridge

final class CodexAgentTests: XCTestCase {
    let agent = AgentRun(harness: .codex, executable: "/fake/codex")
    func testCodexIsAnAgentAndUsesCheckedRoleScopedTools() {
        XCTAssertTrue(AgentHarness.allCases.contains(.codex))
        XCTAssertEqual(AgentHarness.codex.title, "Codex")
        let args = agent.arguments(prompt: "change the cue", folder: URL(fileURLWithPath: "/a score"), pondside: "/app bundle/pondside", role: .patch)
        XCTAssertEqual(args.first, "exec")
        XCTAssertTrue(args.contains("--ignore-user-config"))
        XCTAssertTrue(args.contains("--skip-git-repo-check"))
        XCTAssertTrue(args.contains("sandbox_mode=\"read-only\""))
        XCTAssertTrue(args.contains("approval_policy=\"never\""))
        XCTAssertTrue(args.contains { $0.hasPrefix("mcp_servers=") && $0.contains("default_tools_approval_mode=\"approve\"") })
        XCTAssertTrue(args.contains("features.shell_tool=false"))
        XCTAssertTrue(args.contains("web_search=\"disabled\""))
        XCTAssertTrue(args.contains { $0.contains("args=[\"mcp\",\"--role\",\"patch\"]") && $0.contains("required=true") })
        XCTAssertFalse(args.contains("--dangerously-bypass-approvals-and-sandbox"))
        // The sandbox blocks only native writes; Codex must still edit through MCP.
        XCTAssertTrue(args.contains { $0.hasPrefix("developer_instructions=") && $0.contains("edit_files") && $0.contains("read-only sandbox") })
        XCTAssertEqual(args.last, "change the cue")
    }
    func testGraphicsCodexReceivesCoordinatedEditsOnFreshAndResumedTurns() {
        for session: String? in [nil, "thread-123"] {
            let args = agent.arguments(prompt: "split the bar", folder: URL(fileURLWithPath: "/score"),
                                       pondside: "/pondside", session: session, role: .graphics)
            let server = args.first { $0.hasPrefix("mcp_servers=") }
            XCTAssertTrue(server?.contains("args=[\"mcp\",\"--role\",\"graphics\"]") == true)
            XCTAssertFalse(server?.contains("enabled_tools") == true)
            XCTAssertFalse(server?.contains("disabled_tools") == true)
            XCTAssertTrue(MCPServer.tools(for: .graphics).contains { $0.name == "edit_files" })
            XCTAssertTrue(MCPServer.tools(for: .graphics).contains { $0.name == "read_source" })
        }
        let tool = #"{"type":"item.started","item":{"type":"mcp_tool_call","server":"pondside","tool":"edit_files","status":"in_progress"}}"#
        XCTAssertEqual(agent.activity(tool[...]), "editing")
    }

    func testResumeUsesTheExplicitThread() {
        let args = agent.arguments(prompt: "again", folder: URL(fileURLWithPath: "/score"), pondside: "/pondside", session: "thread-123")
        XCTAssertEqual(Array(args.prefix(2)), ["exec", "resume"])
        XCTAssertEqual(Array(args.suffix(2)), ["thread-123", "again"])
        XCTAssertFalse(args.contains("--last"))
        XCTAssertTrue(args.contains { $0.hasPrefix("developer_instructions=") })
        XCTAssertTrue(args.contains { $0.hasPrefix("mcp_servers=") && $0.contains("default_tools_approval_mode=\"approve\"") })
    }
    func testCodexEventsProduceReplyThreadAndActivity() {
        let output = #"{"type":"thread.started","thread_id":"thread-123"}"# + "\n"
            + #"{"type":"item.completed","item":{"id":"1","type":"agent_message","text":"Cue 1: reverb 0.2 → 0.4."}}"# + "\n"
            + #"{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":20}}"#
        let result = agent.parse(output, status: 0)
        XCTAssertFalse(result.failed)
        XCTAssertEqual(result.sessionID, "thread-123")
        XCTAssertEqual(result.summary, "Cue 1: reverb 0.2 → 0.4.")
        XCTAssertNil(result.costUSD)
        let tool = #"{"type":"item.started","item":{"type":"mcp_tool_call","server":"pondside","tool":"edit","status":"in_progress"}}"#
        XCTAssertEqual(agent.activity(tool[...]), "editing")
        XCTAssertEqual(AgentStreamEvents.describe(tool[...], harness: .codex).first?.event, "tool")
    }
    func testFailureAndInterruptedStreamsAreNotReportedAsSuccess() {
        let error = #"{"type":"turn.failed","error":{"message":"Usage limit reached"}}"#
        XCTAssertTrue(agent.parse(error, status: 1).failed)
        XCTAssertTrue(agent.parse(error, status: 1).providerProblem)
        XCTAssertTrue(agent.parse(#"{"type":"thread.started","thread_id":"x"}"#, status: 0).failed)
        let recovered = #"{"type":"error","message":"Reconnecting"}"# + "\n" + #"{"type":"turn.completed"}"#
        XCTAssertFalse(agent.parse(recovered, status: 0).failed)
    }
    func testExecSessionsResumeAndResetWithThePatchRole() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-codex-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = folder.appendingPathComponent("codex")
        // POSIX sh, not Python: CI's Swift container has no python3. Each run
        // writes its arguments, NUL-separated, to the next free run-N file.
        let script = #"""
        #!/bin/sh
        n=0
        while [ -e "run-$n" ]; do n=$((n + 1)); done
        printf '%s\0' "$@" > "run-$n"
        echo '{"type":"thread.started","thread_id":"11111111-2222-4333-8444-555555555555"}'
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"Updated the cue."}}'
        echo '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":2}}'
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let session = AgentSession(agent: AgentRun(harness: .codex, executable: executable.path), folder: folder, pondside: "/fake/pondside", role: .patch)
        let first = await session.send("first request")
        let second = await session.send("follow-up")
        XCTAssertFalse(first.failed)
        XCTAssertFalse(second.failed)
        XCTAssertEqual(second.summary, "Updated the cue.")
        XCTAssertEqual(session.turns, 2)
        session.reset()
        let third = await session.send("fresh request")
        XCTAssertFalse(third.failed)
        let runs = try (0..<3).map { n in
            try Data(contentsOf: folder.appendingPathComponent("run-\(n)"))
                .split(separator: 0, omittingEmptySubsequences: false).dropLast()
                .map { String(decoding: $0, as: UTF8.self) }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("run-3").path))
        XCTAssertEqual(runs.count, 3)
        XCTAssertFalse(runs[0].contains("resume"))
        XCTAssertEqual(Array(runs[1].prefix(2)), ["exec", "resume"])
        XCTAssertEqual(runs[1][runs[1].count - 2], first.sessionID)
        XCTAssertFalse(runs[2].contains("resume"))
        XCTAssertTrue(runs.allSatisfy { $0.contains { $0.contains("\"--role\",\"patch\"") } })
        XCTAssertTrue(runs.allSatisfy { $0.last?.contains("pondside://patch-contract") == true })
        session.close()
    }

}

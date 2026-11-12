import Foundation
import XCTest
import PondsideCore
import PondsideTiming
@testable import PondsideEngrave

/// `patch_check`'s report: the patch's code run in sclang only, its server
/// messages read back per SynthDef (`PatchActivity`), and what it posted
/// (`Posts`). docs/SUPERCOLLIDER.md, "How the patch agent checks its work".
final class PatchActivityTests: XCTestCase {
    /// A drone held from before the window, a gated synth released in it,
    /// grains started in it, a glide on a control and a bus set.
    private let dump = """
    #def\tdrone\tnogate
    #def\tpad\tgate
    #def\tgrain\tnogate
    #def\tclick\tnogate
    0\tg_new\t2000\t1\t1
    0.2\ts_new\tdrone\t1001\t0\t2000\tout\t20\tlevel\tc45
    1\ts_new\tpad\t1002\t1\t1\tamp\t0.2\tgate\t1
    2\ts_new\tclick\t1003\t0\t1\tamp\t0.5
    10\ts_new\tgrain\t1010\t0\t1\tamp\t0.04\tbuf\t3
    11\ts_new\tgrain\t1011\t0\t1\tamp\t0.09\tbuf\t8
    11.5\tn_set\t1001\tlevel\t6
    12\tn_set\t1002\tgate\t0
    12.5\tc_set\t45\t1
    13\t/c_set\t45\t6
    20\tn_free\t2000
    """

    func testItReadsTheMessagesAndTheSynthDefs() {
        let a = PatchActivity(dump: dump)
        XCTAssertEqual(a.messages.count, 11)
        XCTAssertEqual(a.messages.first, .init(time: 0, command: "g_new", args: ["2000", "1", "1"]))
        XCTAssertEqual(a.messages[9].command, "c_set", "a leading slash is dropped")
        XCTAssertEqual(a.gated, ["drone": false, "pad": true, "grain": false, "click": false])
        XCTAssertEqual(PatchActivity.command("9"), "s_new", "commands by number too")
    }

    func testTheWindowShowsWhatStartedRanWasReleasedAndSet() {
        let report = PatchActivity(dump: dump).summary(from: 10, to: 15)
        XCTAssertTrue(report.contains(#"\grain: 2 started (10.00 s–11.00 s): amp 0.04–0.09, buf 3–8"#), report)
        XCTAssertTrue(report.contains(#"\drone: 1 still running from before: node 1001 from 0.20 s (out 20, level c45); set level 6 at 11.50 s"#), report)
        XCTAssertTrue(report.contains(#"\pad: 1 still running from before (gate not released)"#), report)
        XCTAssertTrue(report.contains("1 released (gate 0) in the window"), report)
        XCTAssertTrue(report.contains("bus 45 1, 6 (12.50 s–13.00 s)"), report)
        XCTAssertTrue(report.contains(#"\click: 1 still running from before"#), "a SynthDef with few synths and no gate lasts until freed")
        let lines = report.split(separator: "\n").map(String.init)
        XCTAssertLessThan(lines.firstIndex { $0.contains(#"\grain"#) }!, lines.firstIndex { $0.contains(#"\pad"#) }!,
                          "what started or changed in the window comes first")
    }

    func testFreeingAGroupEndsItsSynthsAndALaterWindowSaysWhatStopped() {
        let report = PatchActivity(dump: dump).summary(from: 21, to: 25)
        XCTAssertFalse(report.contains(#"\drone: 1 still running"#), "n_free of its group freed it")
        XCTAssertTrue(report.contains("Not in this window (last started):"), report)
        XCTAssertTrue(report.contains(#"\pad 1.00 s, \drone 0.20 s"#), "released and freed: stopped, latest first")
    }

    func testManyUngatedSynthsCountOnlyTheirStarts() {
        let starts = (0..<20).map { "\(Double($0) * 0.1)\ts_new\tgrain\t\(3000 + $0)\t0\t1\tamp\t0.1" }.joined(separator: "\n")
        let report = PatchActivity(dump: "#def\tgrain\tnogate\n" + starts).summary(from: 5, to: 6)
        XCTAssertTrue(report.contains("Nothing sounds in this window"), report)
    }

    func testTheClassLibrarysRoutingIsCountedNotListed() {
        let report = PatchActivity(dump: "0\ts_new\tsystem_link_audio_2\t1500\t0\t1\tin\t8\tgate\t1").summary(from: 1, to: 2)
        XCTAssertFalse(report.contains(#"\system_link"#), report)
        XCTAssertTrue(report.contains("(and 1 of the class library's routing synths, system_link_*)"), report)
    }

    func testPostsAreFiledUnderTheirCueWithoutPondsidesOwnLines() {
        let output = """
        compiling class library...
        \(PatchRender.setupMarker)
        2026-11-12 09:06:09.442 sclang[18485:10568031] ApplePersistence=NO
        Loaded 15 samples
        PONDSIDE-NRT setup: an s.sync waited 2 s
        \(PatchContract.readyMarker)
        \(PatchRender.startedMarker)
        mockup from 0 s
        \(Posts.markPrefix)cue 1 · 0.50 s
        swell pb1
        swell pb1
        ERROR in a cue: oops
        \(Posts.markPrefix)cue 2 · 3.00 s
        \(Posts.markPrefix)cue 3 · 5.00 s
        DIAG level 6
        \(PatchRender.doneMarker)
        after the end
        """
        let posts = Posts(output: output)
        XCTAssertEqual(posts.setup, ["Loaded 15 samples"])
        XCTAssertEqual(posts.piece.map(\.label), ["", "cue 1 · 0.50 s", "cue 3 · 5.00 s"], "cue 2 posted nothing")
        XCTAssertEqual(posts.piece[1].lines, ["swell pb1", "swell pb1"])
        let text = posts.describe()
        XCTAssertTrue(text.contains("swell pb1  (×2)"), text)
        XCTAssertTrue(text.contains("after cue 3 · 5.00 s:\n    DIAG level 6"), text)
        XCTAssertFalse(text.contains("oops") || text.contains("after the end"), text)
    }

    func testALongRunKeepsTheLinesNearestTheWindow() {
        var output = PatchRender.startedMarker + "\n"
        for cue in 1...30 { output += "\(Posts.markPrefix)cue \(cue) · \(cue).00 s\n" + (0..<5).map { "cue \(cue) line \($0)" }.joined(separator: "\n") + "\n" }
        let text = Posts(output: output).describe(limit: 20)
        XCTAssertLessThanOrEqual(text.split(separator: "\n").count, 22, text)
        XCTAssertTrue(text.contains("cue 30 line 4"), text)
        XCTAssertFalse(text.contains("cue 1 line 0"), text)
        XCTAssertTrue(text.contains("earlier lines left out"), text)
    }

    func testTheScriptDumpsInsteadOfRenderingAndPostsTheMarks() {
        let wav = URL(fileURLWithPath: "/m.wav"), out = URL(fileURLWithPath: "/o.wav"), osc = URL(fileURLWithPath: "/s.osc")
        let script = PatchRender.script(patch: "", wav: wav, out: out, osc: osc, tail: 0, until: 12,
                                        dump: URL(fileURLWithPath: "/d/messages.txt"), marks: [(seconds: 3, line: "PONDSIDE-NRT @ cue 2 · 3.00 s")])
        XCTAssertTrue(script.contains("File.use(\"/d/messages.txt\""), script)
        XCTAssertTrue(script.contains("[[3.0, \"PONDSIDE-NRT @ cue 2 · 3.00 s\"]]"), script)
        XCTAssertTrue(PatchRender.clockClass.contains("run { |end, onError, marks|"))
        XCTAssertFalse(PatchRender.script(patch: "", wav: wav, out: out, osc: osc).contains("messages.txt"), "the mix still renders")
    }

    /// The real thing: a cue's synths and posts, in sclang only, with no wav written.
    func testRunningTheCodeReportsACuesSynthsAndPosts() async throws {
        guard let sclang = SuperColliderToolchain.findSclang() else { throw XCTSkip("sclang not installed") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-run-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let renders = dir.appendingPathComponent("renders")
        try FileManager.default.createDirectory(at: renders, withIntermediateDirectories: true)
        let rate = 48000, bytes = 2 * rate * 4
        var d = Data("RIFF".utf8)
        func u32(_ v: Int) { d.append(contentsOf: (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        func u16(_ v: Int) { d.append(contentsOf: (0..<2).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        u32(36 + bytes); d.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(2); u32(rate); u32(rate * 4); u16(4); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(bytes); d.append(Data(count: bytes))
        try d.write(to: renders.appendingPathComponent("p.wav"))
        try Data("0.500\t1\tcue 1\n".utf8).write(to: renders.appendingPathComponent("p.cues"))
        var text = HandlerSync.patchStarter(CueSheet(log: TimingLog(rows: []), score: "p.ly"), name: "p")
        text = text.replacingOccurrences(of: HandlerSync.cuesAnchor, with: """
        \(HandlerSync.cuesAnchor)
        SynthDef(\\blip, { |amp = 0.5| Out.ar(0, SinOsc.ar(1000) * EnvGen.kr(Env.linen(0, 0.1, 0), doneAction: 2) * amp ! 2) }).add;
        ~cue[\\cue1] = { |cue| Synth(\\blip, [\\amp, 0.25]); "DIAG cue one ran".postln; 1.wait; fork { Synth(\\blip, [\\amp, 0.75]) } };
        """)
        let patch = dir.appendingPathComponent("patch/p.scd")
        try FileManager.default.createDirectory(at: patch.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: patch)
        try PatchMigration.ensureEngine(patch: patch, name: "p")
        let run = try await PatchRender.runCode(sclang: sclang, patch: patch, wav: renders.appendingPathComponent("p.wav"), until: 2,
                                                marks: [(seconds: 0.5, line: Posts.markPrefix + "cue 1 · 0.50 s")], timeout: 120)
        XCTAssertEqual(run.problems, [])
        XCTAssertTrue(run.posts.piece.contains { $0.label == "cue 1 · 0.50 s" && $0.lines.contains("DIAG cue one ran") }, run.posts.describe())
        let report = run.activity.summary(from: 0.5, to: 2)
        XCTAssertTrue(report.contains(#"\blip: 2 started (0.50 s–1.50 s): amp 0.25–0.75"#), report)
        XCTAssertFalse(FileManager.default.fileExists(atPath: renders.appendingPathComponent("p.mix.wav").path), "no audio")
    }
}

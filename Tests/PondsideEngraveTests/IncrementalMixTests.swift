import Foundation
import XCTest
import PondsideCore
import PondsideTiming
@testable import PondsideEngrave

/// The incremental mix (docs/INCREMENTAL_MIX_PLAN.md): the OSC score it
/// reads and writes, the plan it cuts the score into, the cache of what each
/// unit contributes, and, with SuperCollider, that rendering by units sounds
/// like rendering the whole score and renders again only what an edit changed.
final class IncrementalMixTests: XCTestCase {
    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-incremental-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func msg(_ c: String, _ a: [OSCScore.Value]) -> OSCScore.Message { .init(command: c, args: a) }

    // MARK: OSC

    func testAnOSCScoreReadsBackAsItWasWritten() throws {
        let events: [OSCScore.Event] = [
            .init(time: 0, message: msg("/g_new", [.int(1), .int(0), .int(0)])),
            .init(time: 0, message: .init(command: "/s_new", number: 9, args: [.string("x"), .int(1000), .int(0), .int(1), .string("freq"), .float(440), .string("mod"), .string("c12")])),
            .init(time: 1.5, message: msg("/b_allocRead", [.int(3), .string("/a.wav"), .int(0), .int(-1), .blob([1, 2, 3, 4, 5])])),
            .init(time: 2, message: msg("/n_setn", [.int(1000), .string("arr"), .int(2), .tag("["), .float(1), .float(2), .tag("]")])),
        ]
        let score = OSCScore(events: events)
        let back = try OSCScore(data: score.encoded())
        XCTAssertEqual(back.events, events)
        XCTAssertEqual(back.events[1].message.command, "/s_new", "a command sent as a number is named")
        XCTAssertEqual(back.events[2].time, 1.5, accuracy: 1e-9)
        XCTAssertEqual(back.encoded(), score.encoded(), "byte for byte")
    }

    /// `Buffer.alloc(…, completionMessage:)` sends its synth inside the
    /// b_alloc, before the sample rate: it becomes an event of its own.
    func testACompletionMessageBecomesAnEvent() {
        let inner = OSCScore.encode(msg("/s_new", [.string("rec"), .int(5), .int(1), .int(0)]))
        let score = OSCScore(events: [.init(time: 1, message: msg("/b_alloc", [.int(4), .int(100), .int(1), .blob(inner), .float(48000)]))])
        let (lifted, tags) = score.liftingCompletions(tags: ["c"])
        XCTAssertEqual(lifted.events.map(\.message.command), ["/b_alloc", "/s_new"])
        XCTAssertEqual(tags, ["c", "c"])
        XCTAssertEqual(lifted.events[0].message.args, [.int(4), .int(100), .int(1), .int(0), .float(48000)])
        XCTAssertEqual(lifted.events[1].tag, score.events[0].tag)
    }

    func testBundlesOfOneTimeStayUnderTheLimit() throws {
        let events = (0..<200).map { i in OSCScore.Event(time: 1, message: msg("/c_set", [.int(Int32(i)), .float(0.5)])) }
        let data = OSCScore(events: events).encoded(limit: 1000)
        var i = 0, bundles = 0
        let b = [UInt8](data)
        while i < b.count {
            let size = Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
            XCTAssertLessThanOrEqual(size, 1000)
            i += 4 + size; bundles += 1
        }
        XCTAssertGreaterThan(bundles, 1)
        XCTAssertEqual(try OSCScore(data: data).events, events)
    }

    // MARK: Metadata

    func testTheRecordersMetadataIsRead() {
        let meta = MixMeta(text: """
        program\texec ./scsynth
        options\t -a 1024 -o 2
        sr\t48000
        end\t12.5
        outs\t2
        cue\t0\t1
        cue\t4.5\t2
        era\t0\taudio\talloc\t16\t2
        era\t3\taudio\tfree\t16\t0
        tags\tppsc
        def\tfx
        ctl\tin\t0\t1\t16
        ctl\tout\t1\t1\t0
        io\tIn\taudio\tc0+0\t2
        io\tReplaceOut\taudio\tc1+0\t2
        io\tIn\tcontrol\tC3\t1
        buf\tw\tc2+0
        done\tk2.0
        def\tblob\topaque
        """)
        XCTAssertEqual(meta.end, 12.5)
        XCTAssertEqual(meta.cues.map(\.name), ["1", "2"])
        XCTAssertEqual(meta.eras.count, 2)
        XCTAssertEqual(meta.tags, ["p", "p", "s", "c"])
        let fx = meta.defs["fx"]!
        XCTAssertEqual(fx.io.count, 3)
        XCTAssertEqual(fx.io[0].bus, .control(0, 0))
        XCTAssertTrue(fx.io[1].replaces)
        XCTAssertEqual(fx.io[2].bus, .controlBlock(3))
        XCTAssertEqual(fx.bufferWrites, [.control(2, 0)])
        XCTAssertEqual(fx.control(named: "out")?.index, 1)
        XCTAssertFalse(meta.defs["blob"]!.analysed)
    }

    // MARK: Plan

    /// Two sources in two cues, an effect reading both from bus 16, and a
    /// master replacing the output.
    private func sampleScore() -> (OSCScore, MixMeta) {
        var meta = MixMeta()
        meta.end = 10
        meta.outputs = 2
        meta.cues = [(0, "1"), (4, "2")]
        var src = MixMeta.Def(name: "src", analysed: true)
        src.controls = [.init(name: "out", index: 0, defaults: [0]), .init(name: "freq", index: 1, defaults: [440])]
        src.io = [.init(kind: .out, audio: true, bus: .control(0, 0), channels: 1)]
        var fx = MixMeta.Def(name: "fx", analysed: true)
        fx.controls = [.init(name: "in", index: 0, defaults: [16]), .init(name: "out", index: 1, defaults: [0])]
        fx.io = [.init(kind: .read, audio: true, bus: .control(0, 0), channels: 1), .init(kind: .out, audio: true, bus: .control(1, 0), channels: 2)]
        var master = MixMeta.Def(name: "master", analysed: true)
        master.io = [.init(kind: .read, audio: true, bus: .constant(0), channels: 2), .init(kind: .replace, audio: true, bus: .constant(0), channels: 2)]
        meta.defs = ["src": src, "fx": fx, "master": master]
        let events: [OSCScore.Event] = [
            .init(time: 0, message: msg("/g_new", [.int(1), .int(0), .int(0)])),
            .init(time: 0, message: msg("/d_loadDir", [.string("/defs")])),
            .init(time: 0, message: msg("/s_new", [.string("master"), .int(1000), .int(3), .int(1)])),
            .init(time: 0, message: msg("/s_new", [.string("fx"), .int(1001), .int(1), .int(1), .string("in"), .float(16)])),
            .init(time: 1, message: msg("/s_new", [.string("src"), .int(1002), .int(0), .int(1), .string("out"), .float(16)])),
            .init(time: 5, message: msg("/s_new", [.string("src"), .int(1003), .int(0), .int(1), .string("out"), .float(16), .string("freq"), .float(220)])),
            .init(time: 6, message: msg("/n_free", [.int(1002)])),
            .init(time: 10, message: msg("/c_set", [.int(0), .int(0)])),
        ]
        meta.tags = ["p", "p", "s", "s", "c", "c", "c", "p"]
        return (OSCScore(events: events), meta)
    }

    func testAScoreIsCutIntoUnitsByCueAndBus() {
        let (score, meta) = sampleScore()
        let plan = MixPlan(score: score, meta: meta)
        XCTAssertNil(plan.fallback)
        let labels = plan.units.map(\.label)
        XCTAssertEqual(plan.units.count, 4, "\(labels)")
        let fx = plan.units.first { $0.label.hasPrefix("fx") }!
        let master = plan.units.first { $0.label.hasPrefix("master") }!
        let sources = plan.units.filter { $0.label.hasPrefix("src") }
        XCTAssertEqual(sources.count, 2, "one per cue")
        XCTAssertEqual(Set(fx.inputs.values.flatMap { $0 }), Set(sources.map(\.index)))
        XCTAssertEqual(fx.outputs, [.init(bus: 0, era: -1, version: 0), .init(bus: 1, era: -1, version: 0)])
        XCTAssertEqual(master.outputs.map(\.version), [1, 1], "the master's ReplaceOut makes the output's last version")
        XCTAssertEqual(plan.outputChannels.flatMap { $0 }.map(\.version), [1, 1])
        let at = Dictionary(uniqueKeysWithValues: plan.order.enumerated().map { ($1, $0) })
        for s in sources { XCTAssertLessThan(at[s.index]!, at[fx.index]!) }
        XCTAssertLessThan(at[fx.index]!, at[master.index]!)
        // the n_free of the first source goes with it
        let first = sources.first { $0.start < 2 }!
        XCTAssertTrue(first.events.contains(6))
    }

    func testABusIndexComputedInsideADefFallsBackToOnePass() {
        var (score, meta) = sampleScore()
        meta.defs["fx"]!.io[0].bus = .unknown
        XCTAssertNotNil(MixPlan(score: score, meta: meta).fallback)
        meta.defs["fx"]!.io[0].bus = .control(0, 0)
        score.events[3].message.args[0] = .string("nothing")
        XCTAssertNotNil(MixPlan(score: score, meta: meta).fallback, "a def sclang doesn't know")
    }

    func testAReaderBeforeItsWriterFallsBack() {
        var (score, meta) = sampleScore()
        // the effect at the head of the group, a source added at its tail: after the effect
        score.events[3] = .init(time: 0, message: msg("/s_new", [.string("fx"), .int(1001), .int(0), .int(1), .string("in"), .float(16)]))
        score.events[4] = .init(time: 1, message: msg("/s_new", [.string("src"), .int(1002), .int(1), .int(1), .string("out"), .float(16)]))
        XCTAssertNotNil(MixPlan(score: score, meta: meta).fallback, "a source added after the effect isn't heard by it")
    }

    // MARK: Contributions

    func testAContributionKeepsOnlyItsSound() throws {
        var samples = [Float](repeating: 0, count: 20000)
        for i in 9000..<9100 { samples[i] = Float(i) / 20000 }
        let c = MixContribution(start: 480, samples: samples, chunk: 1024)
        XCTAssertEqual(c.segments.count, 1)
        XCTAssertLessThan(c.segments[0].samples.count, 2100)
        let back = try XCTUnwrap(MixContribution(data: c.encoded()))
        XCTAssertEqual(back, c)
        var out = [Float](repeating: 0, count: 30000)
        back.add(into: &out, origin: 0)
        XCTAssertEqual(out[480 + 9050], samples[9050])
        XCTAssertEqual(out[480 + 8000], 0)
        XCTAssertTrue(MixContribution(start: 0, samples: [Float](repeating: 0, count: 5000)).isSilent)
    }

    func testAWAVRoundTrips() throws {
        let dir = try temp()
        let f = dir.appendingPathComponent("a.wav")
        let samples: [Float] = (0..<1000).map { Float(sin(Double($0) / 10)) * 0.5 }
        try MixAudio.write(f, channels: 2, rate: 48000, samples: samples)
        XCTAssertEqual(try MixAudio.read(f).samples, samples)
        try MixAudio.write(f, channels: 2, rate: 48000, samples: samples, int24: true)
        let back = try MixAudio.read(f)
        XCTAssertEqual(back.channels, 2)
        for (a, b) in zip(back.samples, samples) { XCTAssertEqual(a, b, accuracy: 2e-7) }
    }

    // MARK: With SuperCollider

    /// Two cues, each starting a source on a shared bus, and a nonlinear
    /// effect (a feedback delay through tanh) reading the bus to the output.
    private func project(_ dir: URL, secondFreq: Int) throws -> (patch: URL, wav: URL) {
        let renders = dir.appendingPathComponent("renders")
        try FileManager.default.createDirectory(at: renders, withIntermediateDirectories: true)
        let wav = renders.appendingPathComponent("p.wav")
        if !FileManager.default.fileExists(atPath: wav.path) {
            try PCM(rate: 48000, channels: 2, samples: [Float](repeating: 0, count: 48000 * 4 * 2)).write(to: wav)
        }
        try Data("0.000\t1\tcue 1\n2.000\t2\tcue 2\n".utf8).write(to: renders.appendingPathComponent("p.cues"))
        var text = HandlerSync.patchStarter(CueSheet(log: TimingLog(rows: []), score: "p.ly"), name: "p")
        text = text.replacingOccurrences(of: HandlerSync.cuesAnchor, with: """
        \(HandlerSync.cuesAnchor)
        ~bus = Bus.audio(s, 1);
        SynthDef(\\src, { |out, freq = 440| Out.ar(out, SinOsc.ar(freq) * EnvGen.kr(Env.linen(0.01, 0.5, 0.2), doneAction: 2) * 0.3) }).add;
        SynthDef(\\fx, { |in| var x = In.ar(in), loop = LocalIn.ar(1); var y = (x + (DelayN.ar(loop, 0.2, 0.15) * 0.6)).tanh;
            LocalOut.ar(y); Out.ar(0, y ! 2) }).add;
        s.sync;
        Synth(\\fx, [\\in, ~bus], s.defaultGroup, \\addToTail);
        ~cue[\\cue1] = { |cue| Synth(\\src, [\\out, ~bus, \\freq, 330], s.defaultGroup, \\addToHead) };
        ~cue[\\cue2] = { |cue| Synth(\\src, [\\out, ~bus, \\freq, \(secondFreq)], s.defaultGroup, \\addToHead) };
        """)
        let patch = dir.appendingPathComponent("patch/p.scd")
        try FileManager.default.createDirectory(at: patch.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: patch)
        try PatchMigration.ensureEngine(patch: patch, name: "p")
        return (patch, wav)
    }

    final class Lines: @unchecked Sendable {
        let lock = NSLock()
        var lines: [String] = []
        func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
        var summary: String { lock.lock(); defer { lock.unlock() }; return lines.last { $0.contains("units,") || $0.contains("one pass") } ?? "" }
    }

    func testRenderingByUnitsSoundsLikeTheWholeScoreAndRendersOnlyWhatChanged() async throws {
        guard let sclang = SuperColliderToolchain.findSclang() else { throw XCTSkip("sclang not installed") }
        let dir = try temp()
        let cache = dir.appendingPathComponent("cache")
        var (patch, wav) = try project(dir, secondFreq: 550)
        let whole = dir.appendingPathComponent("whole.wav"), parts = dir.appendingPathComponent("parts.wav")
        try await PatchRender.render(sclang: sclang, patch: patch, wav: wav, out: whole, timeout: 120, cache: cache, incremental: false)
        let first = Lines()
        try await PatchRender.render(sclang: sclang, patch: patch, wav: wav, out: parts, timeout: 120, cache: cache, report: first.add)
        XCTAssertFalse(first.summary.contains("one pass"), first.lines.joined(separator: "\n"))
        let a = try MixAudio.read(whole).samples, b = try MixAudio.read(parts).samples
        XCTAssertEqual(a.count, b.count)
        var peak: Float = 0, diff: Float = 0
        for (x, y) in zip(a, b) { peak = max(peak, abs(x)); diff = max(diff, abs(x - y)) }
        XCTAssertGreaterThan(peak, 0.1, "the patch is heard")
        XCTAssertLessThan(diff, 1e-4, "the units add up to the whole render")

        // nothing changed: nothing rendered
        let again = Lines()
        try await PatchRender.render(sclang: sclang, patch: patch, wav: wav, out: parts, timeout: 120, cache: cache, report: again.add)
        XCTAssertTrue(again.summary.contains(" 0 rendered"), again.summary)

        // the second cue changed: its source, the effect and nothing else
        (patch, wav) = try project(dir, secondFreq: 660)
        let edit = Lines()
        try await PatchRender.render(sclang: sclang, patch: patch, wav: wav, out: parts, timeout: 120, cache: cache, report: edit.add)
        XCTAssertTrue(edit.summary.contains(" 2 rendered"), edit.lines.joined(separator: "\n"))
        let rendered = edit.lines.filter { $0.contains("rendered in") }
        XCTAssertEqual(rendered.filter { $0.contains("src") }.count, 1, "the first cue's source is kept")
    }
}

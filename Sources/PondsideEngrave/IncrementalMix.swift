import Foundation
import PondsideCore
import PondsideMixKernel

/// Renders a recorded patch (the OSC score and metadata sclang's recorder
/// wrote) into the mix, rendering again only the units whose inputs changed
/// (docs/INCREMENTAL_MIX_PLAN.md). Everything kept between mixes is in
/// `cache`, keyed by content; deleting it costs one full render.
public struct IncrementalMix: Sendable {
    /// e.g. `~/Library/Caches/Pondside/Mix/<score>`.
    public var cache: URL
    /// Passes run at once (default: half the cores).
    public var jobs: Int
    /// Bytes the cache may hold before the least recently used entries go.
    public var capacity: Int
    /// Render the whole score in one pass, as when the plan falls back
    /// (`PONDSIDE_MIX_WHOLE=1` too).
    public var whole = ProcessInfo.processInfo.environment["PONDSIDE_MIX_WHOLE"] == "1"

    public init(cache: URL, jobs: Int? = nil, capacity: Int = 6 << 30) {
        self.cache = cache
        let env = ProcessInfo.processInfo.environment["PONDSIDE_MIX_JOBS"].flatMap(Int.init)
        self.jobs = max(1, jobs ?? env ?? max(1, ProcessInfo.processInfo.activeProcessorCount / 2))
        self.capacity = capacity
    }

    /// The cache for a score's patch under the platform's caches folder, or
    /// `PONDSIDE_MIX_CACHE` when set.
    public static func defaultCache(score: URL) -> URL {
        let base: URL
        if let env = ProcessInfo.processInfo.environment["PONDSIDE_MIX_CACHE"], !env.isEmpty {
            base = URL(fileURLWithPath: env)
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            base = caches.appendingPathComponent("Pondside/Mix")
        }
        return base.appendingPathComponent(ContentHash(score.standardizedFileURL.path).description)
    }

    public struct Report: Sendable {
        public var units = 0
        public var rendered = 0
        public var seconds = 0.0
        public var fallback: String?
        /// The units rendered, slowest first: label, why, seconds.
        public var passes: [(label: String, reason: String, seconds: Double)] = []

        public var summary: String {
            if let f = fallback { return String(format: "mix: one pass (%@), %.1f s", f, seconds) }
            return String(format: "mix: %d units, %d rendered, %d cached, %.1f s", units, rendered, units - rendered, seconds)
        }
    }

    public struct Failure: Error, CustomStringConvertible { public var description: String }

    /// scsynth's output from the latest pass (for an error message).
    let lastOutput = LockedBox("")

    // MARK: Recording

    /// Moves a recording (score.osc, meta.txt, defs/) from the render's
    /// temporary folder into the cache, pointing the score at its defs'
    /// new place. Returns the recording's folder.
    public func keep(recording dir: URL, as name: String = UUID().uuidString, problems: [String] = []) throws -> URL {
        let fm = FileManager.default
        let defsDir = dir.appendingPathComponent("defs")
        var defBytes: [String: Data] = [:]
        for f in (try? fm.contentsOfDirectory(atPath: defsDir.path)) ?? [] where f.hasSuffix(".scsyndef") {
            defBytes[f] = try Data(contentsOf: defsDir.appendingPathComponent(f))
        }
        var h = ""
        for k in defBytes.keys.sorted() { h += k + ContentHash(bytes: defBytes[k]!).description }
        let defsKey = ContentHash(h).description
        let keptDefs = cache.appendingPathComponent("defs/\(defsKey)")
        if !fm.fileExists(atPath: keptDefs.path) {
            let tmp = cache.appendingPathComponent("defs/.\(UUID().uuidString)")
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            for (k, v) in defBytes { try v.write(to: tmp.appendingPathComponent(k)) }
            try? fm.moveItem(at: tmp, to: keptDefs)
            try? fm.removeItem(at: tmp)
        }
        var score = try OSCScore(data: Data(contentsOf: dir.appendingPathComponent("score.osc")))
        let old = defsDir.path
        for i in score.events.indices {
            let m = score.events[i].message
            guard m.command == "/d_loadDir" || m.command == "/d_load", let p = m.text(at: 0) else { continue }
            let resolved = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
            for prefix in [old, defsDir.resolvingSymlinksInPath().path] where resolved.hasPrefix(prefix) || p.hasPrefix(prefix) {
                let rest = p.hasPrefix(prefix) ? String(p.dropFirst(prefix.count)) : String(resolved.dropFirst(prefix.count))
                score.events[i].message.args[0] = .string(keptDefs.path + rest)
                break
            }
        }
        // each mix its own (two can run at once: the app's and an agent's check)
        // written aside, then moved into place whole: a mix running at the same time (an agent's
        // check) never reads half a recording
        let recording = cache.appendingPathComponent("recordings/\(name)")
        let tmp = cache.appendingPathComponent("recordings/.\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        try score.encoded().write(to: tmp.appendingPathComponent("score.osc"), options: .atomic)
        try Data(contentsOf: dir.appendingPathComponent("meta.txt")).write(to: tmp.appendingPathComponent("meta.txt"), options: .atomic)
        try Data(keptDefs.path.utf8).write(to: tmp.appendingPathComponent("defs.txt"), options: .atomic)
        try Data(problems.joined(separator: "\n").utf8).write(to: tmp.appendingPathComponent("problems.txt"), options: .atomic)
        _ = try? fm.removeItem(at: recording)
        if (try? fm.moveItem(at: tmp, to: recording)) == nil { try? fm.removeItem(at: tmp) }
        return recording
    }

    // MARK: Rendering

    struct Context: @unchecked Sendable {
        var score: OSCScore
        var meta: MixMeta
        var plan: MixPlan
        var defsDir: URL
        var defHashes: [String: String]
        /// SynthDef name → the file that defines it.
        var defFiles: [String: URL]
        var sampleRate: Int
        var startFrame: [Int]   // per unit
        var endFrame: Int
        var options: String
        var shadowBase: Int
        var bufferBase: Int
        var program: String
    }

    /// Renders the recording in `recording` into `out` (24-bit WAV),
    /// replacing it only when complete.
    public func render(recording: URL, out: URL, log: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Report {
        let began = Date()
        let recorded = try OSCScore(data: Data(contentsOf: recording.appendingPathComponent("score.osc")))
        var meta = MixMeta(text: try String(contentsOf: recording.appendingPathComponent("meta.txt"), encoding: .utf8))
        guard meta.tags.count == recorded.events.count else {
            throw Failure(description: "the recording's tags (\(meta.tags.count)) don't match its \(recorded.events.count) messages")
        }
        // what a command does when it completes (a synth started once a buffer exists) is
        // planned like any other message
        let (score, tags) = recorded.liftingCompletions(tags: meta.tags)
        meta.tags = tags
        let defsDir = URL(fileURLWithPath: (try? String(contentsOf: recording.appendingPathComponent("defs.txt"), encoding: .utf8)) ?? "")
        let plan = MixPlan(score: score, meta: meta)
        log(String(format: "mix: planned in %.1f s", Date().timeIntervalSince(began)))
        let rate = Int(meta.sampleRate.rounded())
        let block = max(1, meta.blockSize)
        // scsynth renders whole blocks, through the one the end falls in: the mix is as long
        let endFrame = (Int((meta.end * Double(rate)).rounded(.down)) / block + 1) * block
        let starts = plan.units.map { min(endFrame, Int(($0.start * Double(rate)).rounded(.down)) / block * block) }
        let shadowBase = max(plan.maxBus + 1, meta.outputs + meta.inputs) + 8
        let channelsNeeded = plan.units.map { $0.inputs.count }.max() ?? 0
        let bufferBase = plan.maxBuffer + 1
        let buffersNeeded = plan.units.map { $0.inputs.count + $0.outputs.count }.max() ?? 0
        var options = meta.options
        options = Self.set(options, "-a", atLeast: shadowBase + channelsNeeded + 8)
        options = Self.set(options, "-b", atLeast: bufferBase + buffersNeeded + 8)
        var hashes: [String: String] = [:]
        var files: [String: URL] = [:]
        for f in ((try? FileManager.default.contentsOfDirectory(atPath: defsDir.path)) ?? []).sorted() where f.hasSuffix(".scsyndef") {
            guard let data = try? Data(contentsOf: defsDir.appendingPathComponent(f)) else { continue }
            let h = ContentHash(bytes: data).description
            for name in Self.defNames(data) {
                hashes[name] = (hashes[name].map { $0 + "|" } ?? "") + h
                // a def the patch sent (sentN) replaces the one sclang knows by the same name
                if files[name] == nil || f.hasPrefix("sent") { files[name] = defsDir.appendingPathComponent(f) }
            }
        }
        let ctx = Context(score: score, meta: meta, plan: plan, defsDir: defsDir, defHashes: hashes, defFiles: files, sampleRate: rate,
                          startFrame: starts, endFrame: endFrame, options: options, shadowBase: shadowBase,
                          bufferBase: bufferBase, program: meta.program)
        var report = Report()
        log("mix: plan: \(plan.units.count) units" + (plan.fallback.map { ", one pass: " + $0 } ?? ""))
        for u in plan.units {
            log("mix: plan: unit \(u.index) [\(u.timeGroup)] \(u.label): in \(u.inputs.keys.sorted().map(\.description).joined(separator: " ")) → out \(u.outputs.map(\.description).joined(separator: " "))")
        }
        // PONDSIDE_MIX_PLAN_ONLY=1: the plan, logged, and nothing rendered (for looking at a patch's units)
        if ProcessInfo.processInfo.environment["PONDSIDE_MIX_PLAN_ONLY"] == "1" {
            report.units = plan.units.count
            report.fallback = plan.fallback
            return report
        }
        if let reason = plan.fallback ?? (whole ? "asked for" : nil) {
            report.fallback = reason
            try await renderWhole(ctx, out: out, log: log)
        } else {
            report = try await renderUnits(ctx, out: out, log: log)
        }
        report.seconds = Date().timeIntervalSince(began)
        trim(keepingSince: began)
        return report
    }

    /// `options` with `flag`'s value at least `value`.
    static func set(_ options: String, _ flag: String, atLeast value: Int) -> String {
        var t = options.split(separator: " ").map(String.init)
        if let i = t.firstIndex(of: flag), i + 1 < t.count {
            if (Int(t[i + 1]) ?? 0) < value { t[i + 1] = String(value) }
        } else { t += [flag, String(value)] }
        return t.joined(separator: " ")
    }

    /// The SynthDef names in a .scsyndef file.
    static func defNames(_ data: Data) -> [String] {
        let b = [UInt8](data)
        guard b.count > 10, b[0] == 0x53, b[1] == 0x43 else { return [] }
        let n = Int(b[8]) << 8 | Int(b[9])
        guard n > 0, b.count > 11 else { return [] }
        let len = Int(b[10])
        guard 11 + len <= b.count else { return [] }
        // only the first name is read cheaply; a file of several defs keys all of them by it
        return [String(decoding: b[11..<(11 + len)], as: UTF8.self)]
    }

    // MARK: One pass

    func renderWhole(_ ctx: Context, out: URL, log: @escaping @Sendable (String) -> Void) async throws {
        let fm = FileManager.default
        // the whole score has a key too: an unchanged one isn't rendered again
        var key = "whole|" + ctx.options + "|" + ctx.program
        var same: [String] = [], tag: UInt64?
        for e in ctx.score.events {
            if tag != e.tag { key += same.sorted().joined(); same = []; tag = e.tag }
            same.append(Self.describe(e, buffersByPath: true))
        }
        key += same.sorted().joined()
        for k in ctx.defHashes.keys.sorted() { key += k + ctx.defHashes[k]! }
        let k = ContentHash(key).description
        let kept = cache.appendingPathComponent("whole/\(k).wav")
        if fm.fileExists(atPath: kept.path) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: kept.path)
            try replace(out, with: kept, copy: true)
            return
        }
        let dir = cache.appendingPathComponent("passes/\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        var events = ctx.score.events
        let afterPrefix = (events.firstIndex { $0.message.command == "/d_loadDir" } ?? 0) + 1
        events.insert(OSCScore.Event(tag: 0, message: .init(command: "/s_new", args: [.string("pondsideSeed"), .int(-1), .int(0), .int(0), .string("seed"), .float(1971)])), at: afterPrefix)
        let osc = dir.appendingPathComponent("whole.osc")
        try OSCScore(events: events).encoded().write(to: osc)
        let wav = dir.appendingPathComponent("whole.wav")
        try await runScsynth(ctx, osc: osc, out: wav, format: "int24")
        try fm.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: wav, to: kept)
        try replace(out, with: kept, copy: true)
    }

    func replace(_ out: URL, with file: URL, copy: Bool) throws {
        let fm = FileManager.default
        let tmp = out.deletingLastPathComponent().appendingPathComponent(".\(out.lastPathComponent).\(UUID().uuidString)")
        if copy { try fm.copyItem(at: file, to: tmp) } else { try fm.moveItem(at: file, to: tmp) }
        _ = try? fm.removeItem(at: out)
        try fm.moveItem(at: tmp, to: out)
    }

    /// A pass's own output goes to /dev/null as raw bytes (its taps are what count).
    func runScsynth(_ ctx: Context, osc: URL, out: URL, header: String = "WAV", format: String, corePlugins: Bool = false) async throws {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var options = ctx.options
        // loading every plugin (a VST host, sc3-plugins) costs scsynth ~0.4 s at start
        if corePlugins, !ctx.meta.plugins.isEmpty, FileManager.default.fileExists(atPath: ctx.meta.plugins) { options += " -U \(q(ctx.meta.plugins))" }
        let command = "\(ctx.program) -N \(q(osc.path)) _ \(q(out.path)) \(ctx.sampleRate) \(header) \(format) \(options)"
        let result = try await ProcessRunner.run("/bin/sh", ["-c", command])
        lastOutput.value = result.stdoutString + result.stderrString
        guard FileManager.default.fileExists(atPath: out.path) else {
            let tail = ((result.stdoutString + result.stderrString).split(separator: "\n").filter { !$0.hasPrefix("nextOSCPacket") }.filter { !$0.contains("dlopen") && !$0.contains("objc[") }.suffix(15)).joined(separator: "\n")
            throw Failure(description: "scsynth didn't render \(osc.lastPathComponent)\n" + tail)
        }
    }

    // MARK: Units

    final class State: @unchecked Sendable {
        let lock = NSLock()
        var keys: [Int: String] = [:]
        var done: Set<Int> = []
        func set(_ u: Int, key: String) { lock.lock(); keys[u] = key; done.insert(u); lock.unlock() }
        func key(_ u: Int) -> String? { lock.lock(); defer { lock.unlock() }; return keys[u] }
        func isDone(_ u: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return done.contains(u) }
    }

    func contributionURL(_ key: String, _ c: MixPlan.Channel) -> URL {
        cache.appendingPathComponent("units/\(key)/\(c).pmc")
    }

    func renderUnits(_ ctx: Context, out: URL, log: @escaping @Sendable (String) -> Void) async throws -> Report {
        let plan = ctx.plan
        let state = State()
        var report = Report()
        report.units = plan.units.count
        var remaining = Set(plan.order)
        var dependencies: [Int: Set<Int>] = [:]
        for u in plan.units { dependencies[u.index] = Set(u.inputs.values.flatMap { $0 }) }
        var passes: [(String, String, Double)] = []
        try await withThrowingTaskGroup(of: (Int, String, (String, Double)?).self) { group in
            var running = 0
            func launchReady() {
                for u in plan.order where remaining.contains(u) && running < jobs {
                    guard dependencies[u]!.allSatisfy({ state.isDone($0) }) else { continue }
                    remaining.remove(u)
                    running += 1
                    let me = self
                    group.addTask { try await me.unit(ctx, u, state: state) }
                }
            }
            launchReady()
            while let (u, key, pass) = try await group.next() {
                running -= 1
                state.set(u, key: key)
                if let (reason, seconds) = pass {
                    passes.append((plan.units[u].label, reason, seconds))
                    log(String(format: "mix: unit %d (%@) rendered in %.1f s: %@", u, plan.units[u].label, seconds, reason))
                }
                launchReady()
            }
        }
        report.rendered = passes.count
        report.passes = passes.sorted { $0.2 > $1.2 }
        // the output: every unit's part of each output channel's last version
        let channels = ctx.meta.outputs
        let frames = ctx.endFrame
        // the output is the sum of these contributions: when `out` already holds that sum
        // (as this cache wrote it last), it stays as it is
        var parts: [String] = []
        for (ch, finals) in plan.outputChannels.enumerated() {
            for u in plan.units { for c in u.outputs where finals.contains(c) { parts.append("\(ch):\(state.key(u.index) ?? "-"):\(c)") } }
        }
        let mixKey = ContentHash(parts.sorted().joined(separator: ";") + "|\(frames)|\(ctx.sampleRate)").description
        let marker = cache.appendingPathComponent("outputs/" + ContentHash(out.standardizedFileURL.path).description)
        func stamp() -> String {
            let a = try? FileManager.default.attributesOfItem(atPath: out.path)
            return "\((a?[.size] as? Int) ?? -1)@\(((a?[.modificationDate] as? Date)?.timeIntervalSince1970) ?? 0)"
        }
        if (try? String(contentsOf: marker, encoding: .utf8)) == mixKey + "|" + stamp() { return report }
        var mix = [Float](repeating: 0, count: frames * channels)
        for (ch, finals) in plan.outputChannels.enumerated() {
            var sum = [Float](repeating: 0, count: frames)
            for u in plan.units {
                for c in u.outputs where finals.contains(c) {
                    if let key = state.key(u.index), let part = try? MixContribution(data: Data(contentsOf: contributionURL(key, c))) {
                        part.add(into: &sum, origin: 0)
                    }
                }
            }
            sum.withUnsafeBufferPointer { s in mix.withUnsafeMutableBufferPointer { m in
                if let sp = s.baseAddress, let mp = m.baseAddress { pmk_interleave(mp, sp, frames, Int32(channels), Int32(ch)) }
            } }
        }
        let tmp = cache.appendingPathComponent("passes/\(UUID().uuidString).wav")
        try FileManager.default.createDirectory(at: tmp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try MixAudio.write(tmp, channels: channels, rate: ctx.sampleRate, samples: mix, int24: true)
        try replace(out, with: tmp, copy: false)
        try? FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data((mixKey + "|" + stamp()).utf8).write(to: marker, options: .atomic)
        return report
    }

    /// One unit: its key, and its pass when the cache doesn't have it.
    func unit(_ ctx: Context, _ u: Int, state: State) async throws -> (Int, String, (String, Double)?) {
        let unit = ctx.plan.units[u]
        let start = ctx.startFrame[u]
        let frames = max(0, ctx.endFrame - start)
        let block = max(1, ctx.meta.blockSize)
        // its inputs: the sums of what the units before it put there; a control bus, once per
        // block, its writer's value (a block late for readers placed before the writer)
        // An input's hash is remembered by the keys of the units that make it (inputs/), so an
        // unchanged mix reads no audio for its keys; the sum itself is made only for a pass.
        func sum(_ c: MixPlan.Channel) -> [Float] {
            let count = c.control ? frames / block + 2 : frames
            let origin = c.control ? start / block - (unit.controlDelay[c] ?? 0) : start
            var sum = [Float](repeating: 0, count: count)
            for p in unit.inputs[c]! {
                guard let key = state.key(p) else { continue }
                if let part = try? MixContribution(data: Data(contentsOf: contributionURL(key, c))) {
                    part.add(into: &sum, origin: origin)
                    if c.control { Self.hold(&sum, part, origin: origin) }
                }
            }
            return sum
        }
        var made: [MixPlan.Channel: [Float]] = [:]
        var inputKey = ""
        for c in unit.inputs.keys.sorted() {
            let producers = unit.inputs[c]!.map { state.key($0) ?? "-" }.sorted().joined(separator: ",")
            let memo = cache.appendingPathComponent("inputs/" + ContentHash("\(c)|\(start)|\(frames)|\(unit.controlDelay[c] ?? 0)|" + producers).description)
            var hash = (try? String(contentsOf: memo, encoding: .utf8)) ?? ""
            if hash.isEmpty {
                let s = sum(c)
                hash = String(MixAudio.hash(s), radix: 16)
                made[c] = s
                try? FileManager.default.createDirectory(at: memo.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(hash.utf8).write(to: memo, options: .atomic)
            }
            inputKey += "\(c)=\(hash);"
        }
        let spec = specKey(ctx, unit)
        let key = ContentHash(spec + "|" + inputKey + "|\(start)|\(ctx.endFrame)").description
        let dir = cache.appendingPathComponent("units/\(key)")
        let fm = FileManager.default
        if unit.outputs.allSatisfy({ fm.fileExists(atPath: contributionURL(key, $0).path) }) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
            return (u, key, nil)
        }
        let began = Date()
        let pass = cache.appendingPathComponent("passes/\(UUID().uuidString)")
        try fm.createDirectory(at: pass, withIntermediateDirectories: true)
        // PONDSIDE_MIX_KEEP_PASSES=1 keeps each pass's score, feeds, taps and scsynth's output
        let keepPass = ProcessInfo.processInfo.environment["PONDSIDE_MIX_KEEP_PASSES"] == "1"
        defer { if keepPass { try? Data(lastOutput.value.utf8).write(to: pass.appendingPathComponent("scsynth.log")) } else { try? fm.removeItem(at: pass) } }
        var feeds: [(MixPlan.Channel, URL)] = []
        for (i, c) in unit.inputs.keys.sorted().enumerated() {
            let f = pass.appendingPathComponent("in\(i).wav")
            try MixAudio.write(f, channels: 1, rate: ctx.sampleRate, samples: made.removeValue(forKey: c) ?? sum(c))
            feeds.append((c, f))
        }
        let taps = unit.outputs.enumerated().map { (i, c) in (c, pass.appendingPathComponent("out\(i).wav")) }
        let osc = pass.appendingPathComponent("unit.osc")
        let core = unit.defs.allSatisfy { ctx.meta.defs[$0]?.extensions.isEmpty ?? false }
        // A unit that reads no audio and writes no control bus (a cue's notes) is rendered only
        // to 20 s after its last message: its taps would otherwise record silence to the end of
        // the piece. If it still sounds there (above -120 dB in the last 2 s), it renders whole.
        let rate = Double(ctx.sampleRate)
        var limit: Int? = nil
        if !unit.inputs.keys.contains(where: { !$0.control }), !unit.outputs.contains(where: \.control) {
            let l = Int(((unit.lastOwnTime + 20) * rate).rounded(.up)) / block * block
            if l < ctx.endFrame { limit = l }
        }
        var recorded: [MixPlan.Channel: [Float]] = [:]
        while true {
            try passScore(ctx, unit, feeds: feeds, taps: taps, until: limit).encoded().write(to: osc)
            try await runScsynth(ctx, osc: osc, out: URL(fileURLWithPath: "/dev/null"), header: "raw", format: "int8", corePlugins: core)
            recorded = [:]
            for (c, f) in taps {
                guard fm.fileExists(atPath: f.path) else {
                    let tail = lastOutput.value.split(separator: "\n").filter { !$0.hasPrefix("nextOSCPacket") && !$0.contains("dlopen") && !$0.contains("objc[") }.suffix(12).joined(separator: "\n")
                    throw Failure(description: "the pass of unit \(u) (\(unit.label)) wrote no \(c)\n" + tail)
                }
                let n = c.control ? frames / block + 1 : (limit.map { $0 - start } ?? frames)
                recorded[c] = Array(try MixAudio.read(f).samples.prefix(n))
            }
            guard let l = limit else { break }
            let window = 2 * ctx.sampleRate
            let stillSounding = recorded.values.contains { s in s.suffix(window).contains { abs($0) > 1e-6 } }
            if !stillSounding || l >= ctx.endFrame { break }
            limit = nil
        }
        let tmp = cache.appendingPathComponent("units/.\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        for (c, _) in taps {
            try MixContribution(start: c.control ? start / block : start, samples: recorded[c] ?? [])
                .encoded().write(to: tmp.appendingPathComponent("\(c).pmc"))
        }
        _ = try? fm.removeItem(at: dir)
        try fm.moveItem(at: tmp, to: dir)
        var why = inputKey.isEmpty ? "new or changed" : "new, changed, or its input changed"
        if keepPass { why += " (" + pass.lastPathComponent + ")" }
        return (u, key, (why, Date().timeIntervalSince(began)))
    }

    /// A control bus holds its value: before its writer's first recorded
    /// block it was 0, after the last it stays at the last value.
    static func hold(_ sum: inout [Float], _ part: MixContribution, origin: Int) {
        let last = part.start + part.frames - 1 - origin
        guard last >= 0, last < sum.count - 1 else { return }
        var v: Float = 0
        for s in part.segments where s.offset + s.samples.count == part.frames { v = s.samples.last ?? 0 }
        for i in (last + 1)..<sum.count { sum[i] = v }
    }

    // MARK: Keys

    /// An event as text for a key; buffer files by path, size and date.
    static func describe(_ e: OSCScore.Event, buffersByPath: Bool, ids: ((Int) -> String)? = nil) -> String {
        var s = "\(e.tag)\(e.message.command)"
        let m = e.message
        let idArgs = idArguments(m)
        for (i, a) in m.args.enumerated() {
            if let ids, idArgs.contains(i), let n = a.number { s += "," + ids(Int(n)); continue }
            switch a {
            case .string(let t) where buffersByPath && m.command.hasPrefix("/b_") && t.hasPrefix("/"):
                let attrs = try? FileManager.default.attributesOfItem(atPath: t)
                let size = (attrs?[.size] as? Int) ?? -1
                let date = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                s += ",\(t)#\(size)@\(date)"
            case .blob(let b): s += ",<\(ContentHash(bytes: b))>"
            default: s += ",\(a)"
            }
        }
        return s + ";"
    }

    /// What a unit's pass does, as text: its events with node and group
    /// ids by first appearance (so ids shifted by edits elsewhere don't
    /// matter), the control buses it reads set from sclang, its defs.
    func specKey(_ ctx: Context, _ unit: MixPlan.Unit) -> String {
        // node and group ids by their rank among the unit's ids: ids shifted by edits elsewhere
        // (every node takes the next id) don't change the key
        var all = Set<Int>()
        for ei in unit.events {
            let m = ctx.score.events[ei].message
            for i in Self.idArguments(m) where i < m.args.count { if let n = m.args[i].number { all.insert(Int(n)) } }
        }
        let rank = Dictionary(uniqueKeysWithValues: all.sorted().enumerated().map { ($1, "#\($0)") })
        func id(_ n: Int) -> String { n <= 1 ? String(n) : (rank[n] ?? String(n)) }
        let own = Set(unit.nodes.map { ctx.plan.nodes[$0].event })
        var nodeIDs = Set(unit.nodes.map { ctx.plan.nodes[$0].id })
        // the groups its nodes sit in, and their parents
        var groups: Set<Int> = []
        for n in unit.nodes { groups.insert(ctx.plan.nodes[n].parent) }
        nodeIDs.formUnion(groups)
        var s = "v1|\(ctx.sampleRate)|\(ctx.program)|\(ctx.options)|"
        for d in unit.defs.sorted() { s += d + "=" + (ctx.defHashes[d] ?? "?") + ";" }
        // messages of one time in any order (sclang sends some from a set, in no fixed order)
        var group: [String] = []
        var groupTag: UInt64?
        func flush() { s += group.sorted().joined(); group = [] }
        for ei in unit.events {
            let e = ctx.score.events[ei]
            let m = e.message
            if groupTag != e.tag { flush(); groupTag = e.tag }
            if !own.contains(ei) {
                switch m.command {
                case "/c_set", "/c_setn", "/c_fill":
                    // only the control buses this unit touches
                    var touches = false
                    var i = 0
                    while i < m.args.count {
                        guard let b = m.int(at: i) else { break }
                        let count = m.command == "/c_set" ? 1 : (m.int(at: i + 1) ?? 1)
                        if (b..<(b + max(1, count))).contains(where: { unit.controlChannels.contains($0) }) { touches = true; break }
                        i += m.command == "/c_set" ? 2 : (m.command == "/c_fill" ? 3 : 2 + count)
                    }
                    if !touches { continue }
                case "/g_new", "/p_new":
                    guard let g = m.int(at: 0), nodeIDs.contains(g) || groups.contains(g) else { continue }
                case "/d_loadDir", "/d_load":
                    continue   // the defs are keyed by their bytes
                default: break
                }
            }
            group.append(Self.describe(e, buffersByPath: true, ids: id))
        }
        flush()
        return s
    }

    static func idArguments(_ m: OSCScore.Message) -> Set<Int> {
        switch m.command {
        case "/s_new": return [1, 3]
        case "/g_new", "/p_new": return Set(stride(from: 0, to: m.args.count, by: 3)).union(stride(from: 2, to: m.args.count, by: 3))
        case "/n_free", "/g_freeAll", "/g_deepFree", "/n_before", "/n_after", "/g_head", "/g_tail": return Set(0..<m.args.count)
        case _ where m.command.hasPrefix("/n_"): return [0]
        default: return []
        }
    }

    // MARK: The pass's score

    /// `until`: the frame the pass stops at (default: the piece's end).
    func passScore(_ ctx: Context, _ unit: MixPlan.Unit, feeds: [(MixPlan.Channel, URL)], taps: [(MixPlan.Channel, URL)],
                   until: Int? = nil) -> OSCScore {
        let plan = ctx.plan
        let feedGroup = 1_900_000_000, tapGroup = feedGroup + 1
        var helper = feedGroup + 2
        let rate = Double(ctx.sampleRate)
        let startTime = Double(ctx.startFrame[unit.index]) / rate + 1e-6
        let frames = (until ?? ctx.endFrame) - ctx.startFrame[unit.index] + 1024
        let stopTag = until.map { OSCScore.tag(Double($0) / Double(ctx.sampleRate)) }
        let blocks = frames / max(1, ctx.meta.blockSize) + 8
        let own = Set(unit.nodes.map { plan.nodes[$0].event })
        let mine = Set(unit.nodes.map { plan.nodes[$0].id })
        var groups = Set<Int>([0, 1])
        var out: [OSCScore.Event] = []
        func msg(_ c: String, _ a: [OSCScore.Value]) -> OSCScore.Message { .init(command: c, args: a) }
        var insertedSetup = false
        var endTag: UInt64 = 0
        func appendSetup(_ tag: UInt64) {
            out.append(.init(tag: tag, message: msg("/g_new", [.int(Int32(feedGroup)), .int(0), .int(0), .int(Int32(tapGroup)), .int(1), .int(0)])))
            for id in unit.randIDs.sorted() {
                helper += 1
                out.append(.init(tag: tag, message: msg("/s_new", [.string("pondsideSeed"), .int(Int32(helper)), .int(0), .int(0),
                                                                      .string("id"), .float(Float(id)), .string("seed"), .float(1971)])))
            }
            var buf = ctx.bufferBase
            for (i, (c, f)) in feeds.enumerated() {
                out.append(.init(tag: tag, message: msg("/b_allocRead", [.int(Int32(buf)), .string(f.path), .int(0), .int(-1)])))
                out.append(.init(time: startTime, message: msg("/s_new", [.string(c.control ? "pondsideFeedK" : "pondsideFeed1"), .int(Int32(helper + 1 + i)), .int(1), .int(Int32(feedGroup)),
                                                                          .string("buf"), .float(Float(buf)), .string("bus"), .float(Float(c.bus)),
                                                                          .string("shadow"), .float(Float(ctx.shadowBase + 1 + i))])))
                buf += 1
            }
            helper += feeds.count + 1
            for (i, (c, _)) in taps.enumerated() {
                let shadow = feeds.firstIndex { $0.0 == c }
                    .map { ctx.shadowBase + 1 + $0 } ?? ctx.shadowBase
                out.append(.init(tag: tag, message: msg("/b_alloc", [.int(Int32(buf + i)), .int(Int32(c.control ? blocks : frames)), .int(1)])))
                out.append(.init(time: startTime, message: msg("/s_new", [.string(c.control ? "pondsideTapK" : "pondsideTap1"), .int(Int32(helper + i)), .int(1), .int(Int32(tapGroup)),
                                                                          .string("buf"), .float(Float(buf + i)), .string("bus"), .float(Float(c.bus)),
                                                                          .string("shadow"), .float(Float(shadow))])))
            }
        }
        for ei in unit.events {
            var e = ctx.score.events[ei]
            if let stop = stopTag, e.tag > stop { continue }
            endTag = max(endTag, e.tag)
            let m = e.message
            switch m.command {
            case "/d_loadDir":
                // only the defs this pass uses, and its own
                let names = unit.defs.union(["pondsideFeed1", "pondsideTap1", "pondsideFeedK", "pondsideTapK", "pondsideSeed"])
                for n in names.sorted() {
                    let f = ctx.defFiles[n] ?? ctx.defsDir.appendingPathComponent(n + ".scsyndef")
                    out.append(.init(tag: e.tag, message: msg("/d_load", [.string(f.path)])))
                }
                insertedSetup = true
                appendSetup(e.tag)
                continue
            case "/d_load":
                // a def the patch sends during the piece (a new version of one) still arrives then
                if e.tag == 0 { continue }
            case "/g_new", "/p_new":
                var args = m.args
                var i = 0
                while i + 2 < args.count + 1, i + 2 < args.count {
                    if let g = args[i].number { groups.insert(Int(g)) }
                    if args[i + 2].number == 0, let a = args[i + 1].number, a == 0 || a == 1 {
                        args[i + 1] = .int(a == 0 ? 3 : 2); args[i + 2] = .int(Int32(a == 0 ? feedGroup : tapGroup))
                    }
                    i += 3
                }
                if insertedSetup { e.message.args = args }
            case "/s_new":
                guard own.contains(ei) else { continue }
                var args = m.args
                let action = m.int(at: 2) ?? 0, target = m.int(at: 3) ?? 1
                if target == 0, action == 0 || action == 1 {
                    args[2] = .int(action == 0 ? 3 : 2); args[3] = .int(Int32(action == 0 ? feedGroup : tapGroup))
                } else if !groups.contains(target) && !mine.contains(target) {
                    // placed against a synth of another unit: against its group instead
                    let n = plan.nodes.first { $0.id == target }
                    args[2] = .int(action == 2 ? 0 : 1)
                    args[3] = .int(Int32(n?.parent ?? 1))
                }
                e.message.args = args
            default: break
            }
            out.append(e)
        }
        // the taps' buffers to files at the end, before the last message
        let buf = ctx.bufferBase + feeds.count
        var writes: [OSCScore.Event] = []
        for (i, (_, f)) in taps.enumerated() {
            writes.append(.init(tag: endTag, message: msg("/b_write", [.int(Int32(buf + i)), .string(f.path), .string("wav"), .string("float")])))
        }
        if let stop = stopTag {
            // a pass cut short ends at its own time
            out += writes.map { OSCScore.Event(tag: stop, message: $0.message) }
            out.append(.init(tag: stop &+ 1, message: msg("/c_set", [.int(0), .int(0)])))
        } else if let last = out.indices.last { out.insert(contentsOf: writes, at: last) } else { out += writes }
        // in time order, keeping the order of events of one time
        let sorted = out.enumerated().sorted { ($0.element.tag, $0.offset) < ($1.element.tag, $1.offset) }.map(\.element)
        return OSCScore(events: sorted)
    }

    // MARK: Cache size

    /// Removes the least recently used units and whole renders past `capacity`.
    /// (Entries this mix used, touched since `since`, stay whatever the size.)
    func trim(keepingSince since: Date = .distantFuture) {
        let fm = FileManager.default
        var entries: [(URL, Date, Int)] = []
        for sub in ["units", "whole"] {
            let dir = cache.appendingPathComponent(sub)
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where !name.hasPrefix(".") {
                let u = dir.appendingPathComponent(name)
                let date = ((try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date) ?? .distantPast
                var size = 0
                if let files = try? fm.contentsOfDirectory(atPath: u.path) {
                    for f in files { size += ((try? fm.attributesOfItem(atPath: u.appendingPathComponent(f).path))?[.size] as? Int) ?? 0 }
                } else { size = ((try? fm.attributesOfItem(atPath: u.path))?[.size] as? Int) ?? 0 }
                entries.append((u, date, size))
            }
        }
        var total = entries.reduce(0) { $0 + $1.2 }
        for (u, date, size) in entries.sorted(by: { $0.1 < $1.1 }) where total > capacity && date < since {
            try? fm.removeItem(at: u)
            total -= size
        }
    }
}

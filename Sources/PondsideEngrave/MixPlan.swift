import Foundation

/// The incremental mix's cut of an OSC score into units
/// (docs/INCREMENTAL_MIX_PLAN.md, "How it works"): each unit is rendered in
/// a pass of its own, fed from the cache with what other units put on the
/// buses it reads, and recorded on the buses other units (or the output)
/// read.
///
/// A plan is computed from the score alone: no audio. When something can't
/// be analysed (a bus index computed inside a SynthDef, a def sclang has no
/// graph for, a reader placed before a writer of the same bus), the plan has
/// a `fallback` reason and the mix renders the whole score in one pass.
public struct MixPlan: Sendable {
    /// An audio bus channel as one use of it: the era is the allocation it
    /// belongs to (`-1`: never allocated, a hardware or fixed bus), the
    /// version counts the `ReplaceOut`/`XOut` nodes before the use.
    ///
    /// A control bus channel (`control`) has no versions: its value is
    /// cached whole, once per block.
    public struct Channel: Hashable, Sendable, Comparable, CustomStringConvertible {
        public var bus: Int
        public var era: Int
        public var version: Int
        public var control = false
        public init(bus: Int, era: Int, version: Int, control: Bool = false) {
            self.bus = bus; self.era = era; self.version = version; self.control = control
        }
        public static func < (a: Channel, b: Channel) -> Bool {
            (a.control ? 1 : 0, a.bus, a.era, a.version) < (b.control ? 1 : 0, b.bus, b.era, b.version)
        }
        public var description: String { control ? "k\(bus)e\(era)" : "b\(bus)e\(era)v\(version)" }
    }

    public struct Node: Sendable {
        public var id: Int
        public var def: String
        /// Index of its `s_new` in the score's events.
        public var event: Int
        public var time: Double
        /// `-1` setup, `-2` before the first cue, else the cue's index.
        public var timeGroup: Int
        public var parent: Int
        public var failed = false
        public var reads: Set<Channel> = []
        public var writes: Set<Channel> = []
        public var bufferReads: Set<Int> = []     // buffer era keys
        public var bufferWrites: Set<Int> = []
        public var readsAnyBuffer = false
        public var replaced: [Int] = []           // audio buses it replaces (ReplaceOut/XOut)
        /// Its neighbours in its group when it was made: (node, is a group).
        public var previous: (Int, Bool)?
        public var next: (Int, Bool)?
    }

    public struct Unit: Sendable {
        public var index: Int
        public var nodes: [Int]
        /// The score events this unit's pass runs (its own and the global
        /// ones it needs), in score order.
        public var events: [Int]
        public var timeGroup: Int
        /// Earliest `s_new`, in seconds.
        public var start: Double
        /// What it reads that other units write: channel → those units.
        public var inputs: [Channel: [Int]]
        /// What it writes that other units, or the output, read.
        public var outputs: [Channel]
        /// Channels its pass reads from a feeder that it also writes plainly
        /// (the tap subtracts the feeder).
        public var buffers: Set<Int>   // buffer numbers its pass needs
        public var allBuffers: Bool
        public var defs: Set<String>
        public var randIDs: Set<Int>
        public var controlChannels: Set<Int>   // kr channels its nodes read or write (raw indices)
        public var label: String
        /// A control bus written by a node placed after this unit's readers
        /// reaches them a block later: 1.
        public var controlDelay: [Channel: Int] = [:]
        /// The time of its last own message (an s_new, an n_set, an n_free).
        public var lastOwnTime: Double = 0
    }

    public var units: [Unit] = []
    /// Units in an order where every unit comes after the units it reads.
    public var order: [Int] = []
    public var nodes: [Node] = []
    /// The output channels' final versions, per hardware output.
    public var outputChannels: [[Channel]] = []
    public var fallback: String?
    /// The highest audio bus, buffer and node number the score uses.
    public var maxBus = 0
    public var maxBuffer = 0
    public var maxNode = 0
    /// Event index → the node ids it targets (for normalizing keys).
    public var tags: [Character] = []

    // MARK: Planning

    public init(score: OSCScore, meta: MixMeta) {
        tags = meta.tags
        var b = Builder(score: score, meta: meta)
        b.run()
        nodes = b.nodes
        units = b.units
        order = b.order
        outputChannels = b.outputChannels
        fallback = b.fallback
        maxBus = b.maxBus
        maxBuffer = b.maxBuffer
        maxNode = b.maxNode
    }

    /// The node tree as scsynth builds it, replayed from the score, with a
    /// position for every node so any two can be put in execution order.
    struct Tree {
        var parent: [Int: Int] = [0: -1]
        var position: [Int: Double] = [0: 0]
        var children: [Int: [Int]] = [0: []]
        var isGroup: Set<Int> = [0]
        /// Set when two neighbours' positions can no longer be split (positions
        /// are kept as they were given, so earlier paths stay comparable).
        var exhausted = false

        func contains(_ id: Int) -> Bool { parent[id] != nil }

        /// Puts `id` where `action` (scsynth's add actions 0–4) and `target`
        /// say. Returns false when the target isn't there (scsynth refuses it).
        mutating func insert(_ id: Int, action: Int, target: Int, group: Bool) -> Bool {
            guard contains(target) else { return false }
            let g: Int, index: Int
            switch action {
            case 0, 1:
                guard isGroup.contains(target) else { return false }
                g = target
                index = action == 0 ? 0 : (children[g]?.count ?? 0)
            case 2, 3, 4:
                guard let p = parent[target], p >= 0, let i = children[p]?.firstIndex(of: target) else { return false }
                g = p
                index = action == 3 ? i + 1 : i
                if action == 4 { remove(target) }
            default: return false
            }
            if contains(id) { remove(id) }
            var list = children[g] ?? []
            let at = min(index, list.count)
            list.insert(id, at: at)
            children[g] = list
            parent[id] = g
            if group { isGroup.insert(id); children[id] = children[id] ?? [] }
            func pos(_ i: Int) -> Double? { i >= 0 && i < list.count ? position[list[i]] : nil }
            let before = pos(at - 1), after = pos(at + 1)
            var p: Double
            switch (before, after) {
            case (nil, nil): p = 0
            case (let b?, nil): p = b + 1024
            case (nil, let a?): p = a - 1024
            case (let b?, let a?): p = (a + b) / 2
            }
            position[id] = p
            if let b = before, p <= b { exhausted = true }
            if let a = after, p >= a { exhausted = true }
            return true
        }

        mutating func remove(_ id: Int) {
            guard let p = parent[id] else { return }
            if isGroup.contains(id) { for c in children[id] ?? [] { remove(c) }; children[id] = nil; isGroup.remove(id) }
            if p >= 0 { children[p]?.removeAll { $0 == id } }
            parent[id] = nil
            position[id] = nil
        }

        func freeAll(_ g: Int, deep: Bool) -> [Int] {
            var gone: [Int] = []
            for c in children[g] ?? [] {
                if isGroup.contains(c) { gone += freeAll(c, deep: deep); if !deep { gone.append(c) } } else { gone.append(c) }
            }
            return gone
        }

        /// root … node, as (group, position) steps.
        func path(_ id: Int) -> [Double] {
            var out: [Double] = []
            var n = id
            while let p = parent[n], p >= 0 { out.append(position[n] ?? 0); n = p }
            return out.reversed()
        }

        func siblings(of id: Int) -> [Int] {
            guard let p = parent[id], p >= 0 else { return [] }
            return children[p] ?? []
        }
    }

    static func before(_ a: [Double], _ b: [Double]) -> Bool {
        for (x, y) in zip(a, b) where x != y { return x < y }
        return a.count < b.count   // a group comes before what it contains
    }

    struct Builder {
        let score: OSCScore
        let meta: MixMeta
        var nodes: [Node] = []
        var units: [Unit] = []
        var order: [Int] = []
        var outputChannels: [[Channel]] = []
        var fallback: String?
        var maxBus = 0, maxBuffer = 0, maxNode = 0

        var tree = Tree()
        var nodeIndex: [Int: Int] = [:]          // live node id → index in nodes
        var paths: [[Double]] = []               // per node, at creation
        var values: [[Int: Set<Double>]] = []    // per node, control index → numbers it held
        var mapped: [[Int: Set<Int>]] = []       // per node, control index → kr channels mapped to it
        var audioMapped: [[Int: Set<Int>]] = []
        var eventNodes: [Int: [Int]] = [:]       // event → node indices it concerns
        var globalEvents: [Int] = []
        var bufferEvents: [Int: [Int]] = [:]     // buffer number → events touching it
        var bufferEra: [Int: Int] = [:]          // buffer number → current era key
        var nextEra = 0
        var groupsEverIn: [Int: [Int]] = [:]     // group → node indices ever in it
        var anonymous = -1_000_000

        init(score: OSCScore, meta: MixMeta) {
            self.score = score
            self.meta = meta
        }

        mutating func fail(_ reason: String) { if fallback == nil { fallback = reason } }

        // MARK: Eras

        /// Per (rate, channel): when an allocation covering it began (its index
        /// in meta.eras) or ended (-1), in time order.
        var timelines: [Bool: [Int: [(Double, Int)]]] = [:]

        mutating func buildTimelines() {
            var open: [Bool: [Int: Int]] = [true: [:], false: [:]]   // start index → era
            var t: [Bool: [Int: [(Double, Int)]]] = [true: [:], false: [:]]
            for (i, e) in meta.eras.enumerated() {
                if e.allocated {
                    open[e.audio]![e.index] = i
                    for c in e.index..<(e.index + max(1, e.channels)) { t[e.audio]![c, default: []].append((e.time, i)) }
                } else if let a = open[e.audio]![e.index] {
                    open[e.audio]![e.index] = nil
                    let n = meta.eras[a].channels
                    for c in e.index..<(e.index + max(1, n)) { t[e.audio]![c, default: []].append((e.time, -1)) }
                }
            }
            timelines = t
        }

        /// The allocation of `bus` in force at `time` (its index in
        /// meta.eras), or -1.
        func era(audio: Bool, bus: Int, time: Double) -> Int {
            guard let line = timelines[audio]?[bus], !line.isEmpty else { return -1 }
            // the last change at or before `time`
            var lo = 0, hi = line.count
            while lo < hi { let mid = (lo + hi) / 2; if line[mid].0 <= time { lo = mid + 1 } else { hi = mid } }
            return lo == 0 ? -1 : line[lo - 1].1
        }

        mutating func cachedEra(audio: Bool, bus: Int, time: Double) -> Int {
            if timelines.isEmpty { buildTimelines() }
            return era(audio: audio, bus: bus, time: time)
        }

        // MARK: Replay

        func timeGroup(_ event: Int, _ time: Double) -> Int {
            if event < meta.tags.count, meta.tags[event] == "s" { return -1 }
            var g = -2
            for (i, c) in meta.cues.enumerated() where c.time <= time + 1e-9 { g = i }
            return g
        }

        /// Control pairs from `args[from...]`: name or index, then a number,
        /// a mapping (`c12`, `a12`) or an array in brackets.
        func pairs(_ args: [OSCScore.Value], from: Int, def: MixMeta.Def?) -> [(Int, [OSCScore.Value])] {
            var out: [(Int, [OSCScore.Value])] = []
            var i = from
            while i + 1 < args.count {
                let key = args[i]
                var vals: [OSCScore.Value] = []
                var j = i + 1
                if case .tag("[") = args[j] {
                    j += 1
                    while j < args.count { if case .tag("]") = args[j] { break }; vals.append(args[j]); j += 1 }
                    j += 1
                } else { vals = [args[j]]; j += 1 }
                var index: Int?
                if let n = key.number { index = Int(n) }
                else if let name = key.text, let d = def {
                    // "freq" or an array element "freqs[2]"? sclang sends names only
                    index = d.control(named: name)?.index
                }
                if let index { out.append((index, vals)) }
                i = j
            }
            return out
        }

        mutating func set(_ n: Int, _ index: Int, _ vals: [OSCScore.Value]) {
            for (k, v) in vals.enumerated() {
                if let x = v.number { values[n][index + k, default: []].insert(x) }
                else if let s = v.text, s.count > 1, let ch = Int(s.dropFirst()) {
                    if s.hasPrefix("c") { mapped[n][index + k, default: []].insert(ch) }
                    else if s.hasPrefix("a") { audioMapped[n][index + k, default: []].insert(ch) }
                }
            }
        }

        mutating func run() {
            let events = score.events
            for (ei, e) in events.enumerated() {
                let m = e.message
                switch m.command {
                case "/s_new":
                    guard let defName = m.text(at: 0), var id = m.int(at: 1) else { globalEvents.append(ei); continue }
                    if id < 0 { anonymous -= 1; id = anonymous }
                    maxNode = max(maxNode, id)
                    let action = m.int(at: 2) ?? 0, target = m.int(at: 3) ?? 1
                    let def = meta.defs[defName]
                    let ok = tree.insert(id, action: action, target: target, group: false)
                    var node = Node(id: id, def: defName, event: ei, time: e.time, timeGroup: timeGroup(ei, e.time), parent: tree.parent[id] ?? -1)
                    node.failed = !ok
                    if ok, let sibs = tree.children[node.parent], let i = sibs.firstIndex(of: id) {
                        if i > 0 { node.previous = (sibs[i - 1], tree.isGroup.contains(sibs[i - 1])) }
                        if i + 1 < sibs.count { node.next = (sibs[i + 1], tree.isGroup.contains(sibs[i + 1])) }
                    }
                    let n = nodes.count
                    nodes.append(node)
                    paths.append(ok ? tree.path(id) : [])
                    values.append([:]); mapped.append([:]); audioMapped.append([:])
                    if ok { nodeIndex[id] = n; groupsEverIn[node.parent, default: []].append(n) }
                    for (i, v) in pairs(m.args, from: 4, def: def) { set(n, i, v) }
                    eventNodes[ei] = [n]
                    if def == nil { fail("SynthDef \(defName) isn't known to sclang (sent as bytes?)") }
                case "/n_set", "/n_setn", "/n_fill", "/n_map", "/n_mapn", "/n_mapa", "/n_mapan", "/n_run", "/n_trace", "/n_query", "/n_cmd":
                    guard let id = m.int(at: 0) else { globalEvents.append(ei); continue }
                    if let n = nodeIndex[id] {
                        eventNodes[ei] = [n]
                        let def = meta.defs[nodes[n].def]
                        switch m.command {
                        case "/n_set": for (i, v) in pairs(m.args, from: 1, def: def) { set(n, i, v) }
                        case "/n_setn":
                            var i = 1
                            while i + 1 < m.args.count {
                                let index = m.args[i].number.map { Int($0) } ?? m.text(at: i).flatMap { def?.control(named: $0)?.index }
                                let count = m.int(at: i + 1) ?? 0
                                if let index { set(n, index, Array(m.args[min(m.args.count, i + 2)..<min(m.args.count, i + 2 + count)])) }
                                i += 2 + count
                            }
                        case "/n_map", "/n_mapn", "/n_mapa", "/n_mapan":
                            let step = m.command.hasSuffix("n") ? 3 : 2
                            var i = 1
                            while i + 1 < m.args.count {
                                let index = m.args[i].number.map { Int($0) } ?? m.text(at: i).flatMap { def?.control(named: $0)?.index }
                                let bus = m.int(at: i + 1) ?? -1
                                let count = step == 3 ? (m.int(at: i + 2) ?? 1) : 1
                                if let index, bus >= 0 {
                                    for k in 0..<count {
                                        if m.command.hasPrefix("/n_mapa") { audioMapped[n][index + k, default: []].insert(bus + k) }
                                        else { mapped[n][index + k, default: []].insert(bus + k) }
                                    }
                                }
                                i += step
                            }
                        default: break
                        }
                    } else if tree.isGroup.contains(id) {
                        globalEvents.append(ei)
                    }   // a node that is gone: scsynth ignores it too
                case "/n_free":
                    var ids: [Int] = []
                    for a in m.args { if let x = a.number { ids.append(Int(x)) } }
                    var targets: [Int] = []
                    for id in ids {
                        if let n = nodeIndex[id] { targets.append(n); tree.remove(id); nodeIndex[id] = nil }
                        else if tree.isGroup.contains(id) { for g in tree.freeAll(id, deep: false) { nodeIndex[g] = nil }; tree.remove(id); globalEvents.append(ei) }
                    }
                    if !targets.isEmpty { eventNodes[ei] = targets }
                case "/g_new", "/p_new":
                    var i = 0
                    while i + 2 < m.args.count + 1, let id = m.int(at: i), let action = m.int(at: i + 1), let target = m.int(at: i + 2) {
                        _ = tree.insert(id, action: action, target: target, group: true)
                        maxNode = max(maxNode, id)
                        i += 3
                    }
                    globalEvents.append(ei)
                case "/g_freeAll", "/g_deepFree":
                    for a in m.args {
                        guard let g = a.number.map({ Int($0) }), tree.isGroup.contains(g) else { continue }
                        for c in tree.freeAll(g, deep: m.command == "/g_deepFree") { nodeIndex[c] = nil; tree.remove(c) }
                    }
                    globalEvents.append(ei)
                case "/g_head", "/g_tail", "/n_before", "/n_after", "/n_order":
                    // moves: only scsynth's order changes; not modelled across units
                    let ids = m.args.compactMap { $0.number.map { Int($0) } }
                    let synths = ids.compactMap { nodeIndex[$0] }
                    if synths.isEmpty { globalEvents.append(ei) } else { eventNodes[ei] = synths; if synths.count < ids.count || m.command == "/n_order" { fail("\(m.command) moves nodes (not modelled)") } }
                case "/b_alloc", "/b_allocRead", "/b_allocReadChannel":
                    if let buf = m.int(at: 0) {
                        maxBuffer = max(maxBuffer, buf)
                        nextEra += 1
                        bufferEra[buf] = nextEra
                        bufferEvents[buf, default: []].append(ei)
                    } else { globalEvents.append(ei) }
                case "/b_read", "/b_readChannel", "/b_write", "/b_free", "/b_close", "/b_zero", "/b_set", "/b_setn", "/b_fill", "/b_gen", "/b_get", "/b_getn", "/b_query":
                    if let buf = m.int(at: 0) { maxBuffer = max(maxBuffer, buf); bufferEvents[buf, default: []].append(ei) }
                    else { globalEvents.append(ei) }
                default:
                    globalEvents.append(ei)   // c_set, d_load, …: every pass
                }
            }
            if tree.exhausted { fail("nodes are added between the same two nodes too often to keep their order") }
            if fallback != nil { return }
            resolve()
            if fallback != nil { return }
            partition()
        }

        // MARK: What each node touches

        func numbers(_ n: Int, _ spec: MixMeta.Spec, _ def: MixMeta.Def) -> [Double]? {
            switch spec {
            case .constant(let v): return [v]
            case .control(let i, let off):
                if mapped[n][i] != nil || audioMapped[n][i] != nil { return nil }
                var set = values[n][i] ?? []
                if set.isEmpty, let (c, k) = def.control(at: i), k < c.defaults.count { set.insert(c.defaults[k]) }
                return set.map { $0 + off }
            case .derived, .unknown, .controlBlock: return nil
            }
        }

        // the buffer era a node used buffer `b` in
        var nodeBufferEra: [Int: [Int: Int]] = [:]

        mutating func resolve() {
            // buffer eras at each node's creation
            var era: [Int: Int] = [:]
            var bufAt: [Int: [Int: Int]] = [:]   // event index → snapshot not needed: walk events in order
            _ = bufAt
            var nodeAt: [Int: Int] = [:]          // node event → node
            for (i, n) in nodes.enumerated() { nodeAt[n.event] = i }
            var eraOfNode: [[Int: Int]] = Array(repeating: [:], count: nodes.count)
            var next = 0
            for (ei, e) in score.events.enumerated() {
                switch e.message.command {
                case "/b_alloc", "/b_allocRead", "/b_allocReadChannel":
                    if let b = e.message.int(at: 0) { next += 1; era[b] = next }
                default:
                    if let n = nodeAt[ei] { eraOfNode[n] = era }
                }
            }
            for n in nodes.indices where !nodes[n].failed {
                guard let def = meta.defs[nodes[n].def] else { continue }
                if !def.analysed { fail("SynthDef \(nodes[n].def) has no UGen graph in sclang (read from a file?)"); return }
                let time = nodes[n].time
                for io in def.io {
                    var ranges: [Range<Int>] = []
                    if case .controlBlock(let i) = io.bus, let bases = numbers(n, .control(i, 0), def) {
                        // somewhere in the bus allocated at the control's value
                        for b in bases {
                            let first = Int(b.rounded())
                            let e = cachedEra(audio: io.audio, bus: first, time: time)
                            guard e >= 0 else { fail("SynthDef \(def.name) computes a bus index (\(io.kind.rawValue)) on a bus it didn't allocate"); return }
                            let a = meta.eras[e]
                            ranges.append(a.index..<(a.index + max(1, a.channels) + max(0, io.channels - 1)))
                        }
                    } else if let starts = numbers(n, io.bus, def) {
                        for s in starts { let f = Int(s.rounded()); if f >= 0 { ranges.append(f..<(f + max(1, io.channels))) } }
                    } else {
                        fail("SynthDef \(def.name) computes a bus index (\(io.kind.rawValue))"); return
                    }
                    for range in ranges {
                        for c in range {
                            if io.audio {
                                maxBus = max(maxBus, c)
                                let ch = Channel(bus: c, era: cachedEra(audio: true, bus: c, time: time), version: 0)
                                if io.kind == .feedback { feedbackReads[n, default: []].insert(ch) }
                                if io.writes {
                                    if io.replaces { nodes[n].replaced.append(c) }
                                    rawWrites[n, default: []].append((ch, io.replaces))
                                } else {
                                    rawReads[n, default: []].insert(ch)
                                }
                            } else {
                                let ch = Channel(bus: c, era: cachedEra(audio: false, bus: c, time: time), version: 0, control: true)
                                if io.writes { nodes[n].writes.insert(ch) } else { nodes[n].reads.insert(ch) }
                                controlRaw[n, default: []].insert(c)
                            }
                        }
                    }
                }
                for chans in mapped[n].values {
                    for c in chans { nodes[n].reads.insert(Channel(bus: c, era: cachedEra(audio: false, bus: c, time: time), version: 0, control: true)); controlRaw[n, default: []].insert(c) }
                }
                for chans in audioMapped[n].values {
                    for c in chans { rawReads[n, default: []].insert(Channel(bus: c, era: cachedEra(audio: true, bus: c, time: time), version: 0)); maxBus = max(maxBus, c) }
                }
                for spec in def.bufferReads {
                    if case .derived = spec { continue }
                    guard let bs = numbers(n, spec, def) else { nodes[n].readsAnyBuffer = true; continue }
                    for b in bs where b >= 0 { let k = Int(b.rounded()); nodes[n].bufferReads.insert(eraOfNode[n][k] ?? -(k + 1)); bufferNumbers[n, default: []].insert(k) }
                }
                for spec in def.bufferWrites {
                    if case .derived = spec { continue }
                    guard let bs = numbers(n, spec, def) else { fail("SynthDef \(def.name) writes a buffer it computes the number of"); return }
                    for b in bs where b >= 0 { let k = Int(b.rounded()); nodes[n].bufferWrites.insert(eraOfNode[n][k] ?? -(k + 1)); bufferNumbers[n, default: []].insert(k) }
                }
                for spec in def.randIDs { if let ids = numbers(n, spec, def) { for i in ids { randIDs[n, default: []].insert(Int(i)) } } }
            }
        }

        var rawReads: [Int: Set<Channel>] = [:]
        var rawWrites: [Int: [(Channel, Bool)]] = [:]
        var feedbackReads: [Int: Set<Channel>] = [:]
        var controlRaw: [Int: Set<Int>] = [:]
        var bufferNumbers: [Int: Set<Int>] = [:]
        var randIDs: [Int: Set<Int>] = [:]

        // MARK: Versions, units

        mutating func partition() {
            let live = nodes.indices.filter { !nodes[$0].failed }
            // versions: per (bus, era), the replacers in execution order
            var replacers: [Channel: [Int]] = [:]   // key with version 0
            for n in live { for (ch, rep) in rawWrites[n] ?? [] where rep { replacers[ch, default: []].append(n) } }
            for k in replacers.keys { replacers[k]!.sort { MixPlan.before(paths[$0], paths[$1]) } }
            func version(_ n: Int, _ ch: Channel) -> Int {
                (replacers[ch] ?? []).filter { $0 != n && MixPlan.before(paths[$0], paths[n]) }.count
            }
            for n in live {
                for ch in rawReads[n] ?? [] {
                    var c = ch; c.version = version(n, ch); nodes[n].reads.insert(c)
                }
                for (ch, rep) in rawWrites[n] ?? [] {
                    var c = ch; c.version = version(n, ch)
                    if rep { nodes[n].reads.insert(c); c.version += 1 }
                    nodes[n].writes.insert(c)
                }
            }
            // union-find
            var parent = Array(0..<nodes.count)
            func find(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
            var size = Array(repeating: 1, count: nodes.count)
            var rule = "?"
            let debug = ProcessInfo.processInfo.environment["PONDSIDE_MIX_DEBUG"] == "1"
            func union(_ a: Int, _ b: Int) {
                let ra = find(a), rb = find(b)
                guard ra != rb else { return }
                if debug, size[ra] > 200 || size[rb] > 200, size[ra] + size[rb] > 1000 {
                    print("union \(rule): \(nodes[a].def)[\(nodes[a].timeGroup)] (\(size[ra])) + \(nodes[b].def)[\(nodes[b].timeGroup)] (\(size[rb]))")
                }
                parent[max(ra, rb)] = min(ra, rb); size[min(ra, rb)] = size[ra] + size[rb]
            }
            rule = "a"
            // a. a control bus's writers together (its whole value is then one unit's to cache)
            var krWriters: [Channel: [Int]] = [:]
            for n in live { for c in nodes[n].writes where c.control { krWriters[c, default: []].append(n) } }
            for (_, ws) in krWriters { for w in ws.dropFirst() { union(ws[0], w) } }
            rule = "b"
            // b. buffers a node writes: every node using that buffer, together
            var bufUsers: [Int: [Int]] = [:], bufWritten: Set<Int> = []
            for n in live {
                for b in nodes[n].bufferReads { bufUsers[b, default: []].append(n) }
                for b in nodes[n].bufferWrites { bufUsers[b, default: []].append(n); bufWritten.insert(b) }
            }
            for b in bufWritten { if let us = bufUsers[b], let f = us.first { for u in us { union(f, u) } } }
            rule = "cd"
            // c, d. nodes acting on other nodes: Pause/Free, doneActions that free a neighbour
            for n in live {
                guard let def = meta.defs[nodes[n].def] else { continue }
                for spec in def.nodeTargets {
                    if let ids = numbers(n, spec, def) {
                        for id in ids { if let t = nodes.firstIndex(where: { $0.id == Int(id) && !$0.failed }) { union(n, t) } }
                    } else {
                        // a node found on a control bus (an id a node wrote there): with its writers
                        let kr = nodes[n].reads.filter(\.control)
                        let ws = kr.flatMap { krWriters[$0] ?? [] }
                        if ws.isEmpty { for s in groupsEverIn[nodes[n].parent] ?? [] { union(n, s) } }
                        for w in ws { union(n, w) }
                    }
                }
                for spec in def.doneActions {
                    for a in numbers(n, spec, def) ?? [] {
                        let action = Int(a)
                        let sibs = groupsEverIn[nodes[n].parent] ?? []
                        let mine = paths[n]
                        func neighbours(before: Bool, all: Bool) -> [Int] {
                            let side = sibs.filter { $0 != n && (before ? MixPlan.before(paths[$0], mine) : MixPlan.before(mine, paths[$0])) && !paths[$0].isEmpty }
                            let sorted = side.sorted { MixPlan.before(paths[$0], paths[$1]) }
                            if all { return sorted }
                            return before ? Array(sorted.suffix(1)) : Array(sorted.prefix(1))
                        }
                        func neighbour(_ x: (Int, Bool)?) {
                            guard let (id, group) = x, !group else { return }   // a group exists in every pass
                            if let t = nodes.indices.last(where: { nodes[$0].id == id && nodes[$0].event < nodes[n].event }) { union(n, t) }
                        }
                        switch action {
                        case 3, 5, 9, 11: neighbour(nodes[n].previous)
                        case 4, 6, 10, 12: neighbour(nodes[n].next)
                        case 7: for s in neighbours(before: true, all: true) { union(n, s) }
                        case 8: for s in neighbours(before: false, all: true) { union(n, s) }
                        case 13, 14: for s in sibs { union(n, s) }
                        default: break
                        }
                    }
                }
            }
            rule = "f"
            // f. sources (no audio reads) of one time group, together; the mockup alone
            var sources: [Int: Int] = [:]
            // (only nodes no rule above has joined to others: a glide joined across cues would
            // otherwise join every cue's sources)
            for n in live where !nodes[n].reads.contains(where: { !$0.control }) && nodes[n].def != "pondsideMockup" && size[find(n)] == 1 {
                if let f = sources[nodes[n].timeGroup] { union(f, n) } else { sources[nodes[n].timeGroup] = n }
            }
            // units from the components, then merges until the unit graph is a simple DAG
            func build() -> [Int: [Int]] {
                var comps: [Int: [Int]] = [:]
                for n in live { comps[find(n), default: []].append(n) }
                return comps
            }
            // who writes and who reads each channel (fixed; only the units change)
            var writerNodes: [Channel: [Int]] = [:], readerNodes: [Channel: [Int]] = [:]
            for n in live {
                for c in nodes[n].writes { writerNodes[c, default: []].append(n) }
                for c in nodes[n].reads { readerNodes[c, default: []].append(n) }
            }
            // nodes that read and write the same channels share a signature: each round below
            // works on (unit, signature) pairs, far fewer than the nodes (a cue's notes)
            var signatures: [[Set<Channel>]] = [], sigIndex: [[Set<Channel>]: Int] = [:]
            var sigOf = Array(repeating: 0, count: nodes.count)
            for n in live {
                let key = [nodes[n].reads, nodes[n].writes]
                if let i = sigIndex[key] { sigOf[n] = i } else { sigIndex[key] = signatures.count; sigOf[n] = signatures.count; signatures.append(key) }
            }
            var changed = true
            var rounds = 0
            while changed && rounds < 64 {
                changed = false
                rounds += 1
                let comps = build()
                var unitOf: [Int: Int] = [:]
                for (r, ns) in comps { for n in ns { unitOf[n] = r } }
                var writers: [Channel: Set<Int>] = [:], readers: [Channel: Set<Int>] = [:]
                var pairs = Set<[Int]>()
                for n in live { pairs.insert([unitOf[n]!, sigOf[n]]) }
                for p in pairs {
                    for c in signatures[p[1]][1] { writers[c, default: []].insert(p[0]) }
                    for c in signatures[p[1]][0] { readers[c, default: []].insert(p[0]) }
                }
                // a unit both writing and reading a channel another unit also writes, where it
                // reads before writing or the others don't come first, or a cycle: merge
                var edges: [Int: Set<Int>] = [:]
                for (c, rs) in readers { for w in writers[c] ?? [] { for r in rs where r != w { edges[w, default: []].insert(r) } } }
                rule = "cycle"
                // cycles
                if let cycle = findCycle(edges) { for u in cycle.dropFirst() { union(cycle[0], u) }; changed = true; continue }
                rule = "kr-order"
                // a control bus read both before and after its writer: reader and writer together
                var mixed = false
                for (c, rs) in readers where c.control {
                    let ws = writerNodes[c] ?? []
                    let byUnit = Dictionary(grouping: readerNodes[c] ?? [], by: { unitOf[$0]! })
                    for r in rs {
                        let mine = byUnit[r] ?? []
                        let others = ws.filter { unitOf[$0] != r }
                        guard !others.isEmpty else { continue }
                        let after = others.allSatisfy { w in mine.allSatisfy { MixPlan.before(paths[$0], paths[w]) } }
                        let before = others.allSatisfy { w in mine.allSatisfy { MixPlan.before(paths[w], paths[$0]) } }
                        if !after && !before { union(r, others[0]); mixed = true }
                    }
                }
                if mixed { changed = true; continue }
                rule = "g"
                // g. a chain: what only one unit of the same time group reads goes into that unit
                // (an effect chain's links, the glides of its controls): nothing is kept between them
                let group: [Int: Int] = comps.mapValues { ns in ns.map { nodes[$0].timeGroup }.min() ?? 0 }
                var merged = false
                for (a, rs) in edges.sorted(by: { $0.key < $1.key }) where rs.count == 1 {
                    let b = rs.first!
                    if group[a] == group[b], !outputsReachOutput(a, comps: comps) {
                        union(a, b); merged = true
                    }
                }
                if merged { changed = true }
            }
            let comps = build()
            let roots = comps.keys.sorted { (comps[$0]!.map { nodes[$0].event }.min() ?? 0) < (comps[$1]!.map { nodes[$0].event }.min() ?? 0) }
            var unitOf: [Int: Int] = [:]
            for (u, r) in roots.enumerated() { for n in comps[r]! { unitOf[n] = u } }
            // the output: each hardware channel's last version
            var top: [Int: Int] = [:]
            for n in live { for c in nodes[n].writes where !c.control && c.bus < meta.outputs && c.era == -1 { top[c.bus] = max(top[c.bus] ?? 0, c.version) } }
            outputChannels = (0..<meta.outputs).map { b in [Channel(bus: b, era: -1, version: top[b] ?? 0)] }
            let finals = Set(outputChannels.flatMap { $0 })
            // execution-order checks: what a unit reads from others must come before its readers
            var writersOf: [Channel: [Int]] = [:]
            for n in live { for c in nodes[n].writes { writersOf[c, default: []].append(n) } }
            for (u, r) in roots.enumerated() {
                let ns = comps[r]!.sorted { nodes[$0].event < nodes[$1].event }
                var inputs: [Channel: [Int]] = [:]
                var delays: [Channel: Int] = [:]
                var reads: Set<Channel> = []
                for n in ns { reads.formUnion(nodes[n].reads) }
                for c in reads {
                    let others = (writersOf[c] ?? []).filter { unitOf[$0] != u }
                    guard !others.isEmpty else { continue }
                    let myReaders = ns.filter { nodes[$0].reads.contains(c) }
                    if c.control {
                        // a control bus keeps its value: a reader before the writer hears the last block's
                        let after = others.allSatisfy { w in myReaders.allSatisfy { MixPlan.before(paths[$0], paths[w]) } }
                        let before = others.allSatisfy { w in myReaders.allSatisfy { MixPlan.before(paths[w], paths[$0]) } }
                        guard after || before else { fail("control bus \(c.bus) is read both before and after its writer"); return }
                        delays[c] = after ? 1 : 0
                        inputs[c] = Array(Set(others.map { unitOf[$0]! })).sorted()
                        continue
                    }
                    for w in others {
                        for x in myReaders where !MixPlan.before(paths[w], paths[x]) {
                            if feedbackReads[x]?.contains(Channel(bus: c.bus, era: c.era, version: 0)) == true {
                                fail("\(nodes[x].def) reads bus \(c.bus) with InFeedback from \(nodes[w].def), placed after it")
                            } else {
                                fail("\(nodes[x].def) reads bus \(c.bus) before \(nodes[w].def) writes it")
                            }
                            return
                        }
                    }
                    inputs[c] = Array(Set(others.map { unitOf[$0]! })).sorted()
                }
                var writes: Set<Channel> = []
                for n in ns { writes.formUnion(nodes[n].writes) }
                var outputs: [Channel] = []
                // per bus, only the top version this unit writes can be tapped
                var topOf: [String: Channel] = [:]
                for c in writes { let k = "\(c.control)|\(c.bus)|\(c.era)"; if topOf[k].map({ $0.version < c.version }) ?? true { topOf[k] = c } }
                for c in writes {
                    let readElsewhere = (readerNodes[c] ?? []).contains { unitOf[$0] != u }
                    guard readElsewhere || finals.contains(c) else { continue }
                    if topOf["\(c.control)|\(c.bus)|\(c.era)"] != c {
                        fail("a unit's \(c) is read elsewhere but replaced inside it"); return
                    }
                    outputs.append(c)
                }
                var buffers: Set<Int> = [], defs: Set<String> = [], ids: Set<Int> = [0], krs: Set<Int> = []
                var any = false
                for n in ns {
                    buffers.formUnion(bufferNumbers[n] ?? [])
                    defs.insert(nodes[n].def)
                    ids.formUnion(randIDs[n] ?? [])
                    krs.formUnion(controlRaw[n] ?? [])
                    any = any || nodes[n].readsAnyBuffer
                }
                let label = Dictionary(grouping: ns, by: { nodes[$0].def }).sorted { $0.value.count > $1.value.count }
                    .prefix(3).map { "\($0.key)×\($0.value.count)" }.joined(separator: " ")
                let tg = ns.map { nodes[$0].timeGroup }.min() ?? 0
                units.append(Unit(index: u, nodes: ns, events: [], timeGroup: tg, start: ns.map { nodes[$0].time }.min() ?? 0,
                                  inputs: inputs, outputs: outputs.sorted(), buffers: buffers, allBuffers: any, defs: defs,
                                  randIDs: ids, controlChannels: krs, label: label, controlDelay: delays))
            }
            // each unit's events: its nodes' and the global ones (buffers only when used)
            var own: [Int: [Int]] = [:]
            for (ei, ns) in eventNodes { for n in ns where !nodes[n].failed { own[unitOf[n]!, default: []].append(ei) } }
            for u in units.indices {
                units[u].lastOwnTime = (own[u] ?? []).map { score.events[$0].time }.max() ?? units[u].start
                var evs = Set(own[u] ?? [])
                evs.formUnion(globalEvents)
                if units[u].allBuffers { for (_, es) in bufferEvents { evs.formUnion(es) } }
                else { for b in units[u].buffers { evs.formUnion(bufferEvents[b] ?? []) } }
                units[u].events = evs.sorted()
            }
            // topological order
            var indegree = Array(repeating: 0, count: units.count)
            var out: [Int: [Int]] = [:]
            for u in units { for p in Set(u.inputs.values.flatMap { $0 }) { out[p, default: []].append(u.index); indegree[u.index] += 1 } }
            var ready = (0..<units.count).filter { indegree[$0] == 0 }
            while let u = ready.first {
                ready.removeFirst()
                order.append(u)
                for v in out[u] ?? [] { indegree[v] -= 1; if indegree[v] == 0 { ready.append(v) } }
            }
            if order.count != units.count { fail("the units' inputs form a cycle") }
            if units.count > 4000 { fail("\(units.count) units: too many passes") }
        }

        /// Whether a unit writes something the output itself reads (then it
        /// isn't merged into its consumer: its output is kept apart).
        func outputsReachOutput(_ root: Int, comps: [Int: [Int]]) -> Bool {
            for n in comps[root] ?? [] { for c in nodes[n].writes where !c.control && c.bus < meta.outputs && c.era == -1 { return true } }
            return false
        }

        func findCycle(_ edges: [Int: Set<Int>]) -> [Int]? {
            var state: [Int: Int] = [:]   // 1 visiting, 2 done
            var stack: [Int] = []
            func visit(_ v: Int) -> [Int]? {
                state[v] = 1; stack.append(v)
                for w in edges[v] ?? [] {
                    if state[w] == 1, let i = stack.firstIndex(of: w) { return Array(stack[i...]) }
                    if state[w] == nil, let c = visit(w) { return c }
                }
                stack.removeLast(); state[v] = 2
                return nil
            }
            for v in edges.keys.sorted() where state[v] == nil { if let c = visit(v) { return c } }
            return nil
        }
    }
}

import Foundation
import PondsideTiming

/// What a patch did, read from the messages it sent the server during
/// `PatchRender.runCode` (sclang only, nothing synthesised): which synths
/// each SynthDef started, which were still held when a window began,
/// which were released or freed, the controls set on them, and the control
/// buses set. This is what `patch_check` gives the patch agent instead of
/// levels: it answers "is it playing here, with which settings?" for any
/// patch that keeps Pondside's contract, since every server message goes
/// through the render's recorder whatever the patch's own structure.
///
/// What the messages can't say: how long a synth without a `gate` lasts
/// (its envelope frees it inside scsynth), and what `Out.kr` writes to a
/// bus. A SynthDef without a gate that started only a few synths (an
/// effect, a drone) counts them as running until freed; one that started
/// many (grains, notes with a fixed envelope) counts only its starts.
public struct PatchActivity: Sendable {
    public struct Message: Sendable, Equatable {
        public var time: Double
        public var command: String
        public var args: [String]
    }

    public private(set) var messages: [Message] = []
    /// SynthDef name → whether it has a `gate` control.
    public private(set) var gated: [String: Bool] = [:]

    /// `dump`: the text `PatchRender.runCode` writes, one message per line
    /// (`time⇥command⇥arg…`), after a `#def⇥name⇥gate|nogate` line per SynthDef.
    public init(dump: String) {
        for line in dump.split(separator: "\n", omittingEmptySubsequences: true) {
            let cells = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if cells.first == "#def" {
                if cells.count >= 3 { gated[cells[1]] = cells[2] == "gate" }
                continue
            }
            guard cells.count >= 2, let t = Double(cells[0]) else { continue }
            messages.append(Message(time: t, command: Self.command(cells[1]), args: Array(cells.dropFirst(2))))
        }
    }

    /// `/s_new`, `s_new` and `9` all name the same command.
    static func command(_ raw: String) -> String {
        let name = raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
        let numbers = ["9": "s_new", "11": "n_free", "15": "n_set", "21": "g_new", "24": "g_freeAll",
                       "25": "c_set", "50": "g_deepFree", "63": "p_new"]
        return numbers[name] ?? name
    }

    // MARK: The node tree, replayed

    public struct Node: Sendable {
        public var id: Int
        public var def: String?          // nil for a group
        public var start: Double
        public var parent: Int
        public var args: [(key: String, value: String)]
        public var end: Double?
        public var released: Double?
        public var sets: [(time: Double, key: String, value: String)] = []
    }

    /// Every node the messages up to `until` made, with its end, release
    /// and the controls set on it; and every control bus's values in time.
    func replay(until: Double) -> (nodes: [Node], buses: [Int: [(time: Double, value: String)]]) {
        var nodes: [Int: Node] = [0: Node(id: 0, def: nil, start: 0, parent: -1, args: []),
                                  1: Node(id: 1, def: nil, start: 0, parent: 0, args: [])]
        var order: [Int] = []
        var children: [Int: [Int]] = [:]
        var buses: [Int: [(time: Double, value: String)]] = [:]
        var anonymous = -1_000_000

        func descendants(_ id: Int) -> [Int] {
            var out: [Int] = [], stack = children[id] ?? []
            while let n = stack.popLast() { out.append(n); stack += children[n] ?? [] }
            return out
        }
        func end(_ id: Int, at t: Double) { if nodes[id] != nil, nodes[id]!.end == nil { nodes[id]!.end = t } }
        func add(_ id: Int, def: String?, action: Int, target: Int, at t: Double, args: [(String, String)]) {
            var id = id
            if id < 0 { id = anonymous; anonymous -= 1 }
            let parent: Int
            switch action {
            case 0, 1: parent = target
            case 4: parent = nodes[target]?.parent ?? 1; end(target, at: t)
            default: parent = nodes[target]?.parent ?? 1
            }
            nodes[id] = Node(id: id, def: def, start: t, parent: parent, args: args.map { (key: $0.0, value: $0.1) })
            order.append(id)
            children[parent, default: []].append(id)
        }
        func pairs(_ a: ArraySlice<String>) -> [(String, String)] {
            var out: [(String, String)] = []
            var i = a.startIndex
            while i + 1 < a.endIndex { out.append((a[i], a[i + 1])); i += 2 }
            return out
        }

        for m in messages where m.time <= until {
            let a = m.args, t = m.time
            switch m.command {
            case "s_new":
                guard a.count >= 2, let id = Int(a[1]) else { continue }
                let action = a.count > 2 ? Int(a[2]) ?? 0 : 0
                let target = a.count > 3 ? Int(a[3]) ?? 1 : 1
                add(id, def: a[0], action: action, target: target, at: t, args: pairs(a.dropFirst(4)))
            case "g_new", "p_new":
                var i = 0
                while i < a.count, let id = Int(a[i]) {
                    let action = i + 1 < a.count ? Int(a[i + 1]) ?? 0 : 0
                    let target = i + 2 < a.count ? Int(a[i + 2]) ?? 1 : 1
                    add(id, def: nil, action: action, target: target, at: t, args: [])
                    i += 3
                }
            case "n_free":
                for id in a.compactMap({ Int($0) }) { end(id, at: t); descendants(id).forEach { end($0, at: t) } }
            case "g_freeAll", "g_deepFree":
                for id in a.compactMap({ Int($0) }) { descendants(id).forEach { end($0, at: t) } }
            case "n_set":
                guard let id = a.first.flatMap({ Int($0) }) else { continue }
                let targets = nodes[id]?.def == nil ? descendants(id) : [id]
                for (k, v) in pairs(a.dropFirst()) where Int(k) == nil {
                    for n in targets where nodes[n]?.def != nil && nodes[n]?.end == nil {
                        nodes[n]!.sets.append((t, k, v))
                        if k == "gate", let g = Double(v) {
                            if g <= 0, nodes[n]!.released == nil { nodes[n]!.released = t } else if g > 0 { nodes[n]!.released = nil }
                        }
                    }
                }
            case "c_set":
                for (k, v) in pairs(a[...]) { if let bus = Int(k) { buses[bus, default: []].append((t, v)) } }
            case "c_setn":
                var i = 0
                while i + 1 < a.count, let bus = Int(a[i]), let n = Int(a[i + 1]) {
                    for j in 0..<n where i + 2 + j < a.count { buses[bus + j, default: []].append((t, a[i + 2 + j])) }
                    i += 2 + n
                }
            case "c_fill":
                var i = 0
                while i + 2 < a.count, let bus = Int(a[i]), let n = Int(a[i + 1]) {
                    for j in 0..<n { buses[bus + j, default: []].append((t, a[i + 2])) }
                    i += 3
                }
            default: continue
            }
        }
        return (order.compactMap { nodes[$0] }.filter { $0.def != nil }, buses)
    }

    // MARK: The report

    /// SynthDefs without a gate that started at most this many synths are
    /// taken as lasting (effects, drones) until freed.
    static let lastingStarts = 8

    /// What sounded in `from…to`, per SynthDef, for the agent: one line
    /// each, the busiest first, then what stopped before the window and the
    /// control buses set in it.
    public func summary(from: Double, to: Double, maxDefs: Int = 24) -> String {
        let (nodes, buses) = replay(until: to)
        let byDef = Dictionary(grouping: nodes, by: { $0.def ?? "" })
        let inWindow = messages.filter { $0.time >= from && $0.time <= to }.count

        struct Row { var def: String; var weight: Int; var line: String }
        var rows: [Row] = []
        var stopped: [(def: String, last: Double)] = []
        var plumbing = 0
        for (def, list) in byDef {
            // Pbus/Pfx's own routing synths (the class library's system_link_*)
            if def.hasPrefix("system_") {
                plumbing += list.filter { $0.start <= to && ($0.end.map { $0 >= from } ?? true) }.count
                continue
            }
            let gate = gated[def] ?? list.contains { $0.args.contains { $0.key == "gate" } || $0.sets.contains { $0.key == "gate" } }
            let lasting = gate || list.count <= Self.lastingStarts
            let started = list.filter { $0.start >= from && $0.start <= to }
            let carried = list.filter { n in
                n.start < from && lasting && (n.end.map { $0 >= from } ?? true) && (n.released.map { $0 >= from } ?? true)
            }
            let released = list.filter { n in n.released.map { $0 >= from && $0 <= to } ?? false }
            let freed = list.filter { n in n.end.map { $0 >= from && $0 <= to } ?? false }
            let sets = (started + carried).flatMap { n in n.sets.filter { $0.time >= from && $0.time <= to } }
            if started.isEmpty && carried.isEmpty {
                if let last = list.map(\.start).filter({ $0 < from }).max(), released.isEmpty && freed.isEmpty { stopped.append((def, last)) }
                else if !released.isEmpty || !freed.isEmpty {
                    rows.append(Row(def: def, weight: 0, line: "\\\(def): " + ends(released: released.count, freed: freed.count)))
                }
                continue
            }
            var parts: [String] = []
            if !started.isEmpty {
                let times = started.map(\.start)
                parts.append(started.count == 1 ? "1 started at \(Self.s(times[0]))"
                             : "\(started.count) started (\(Self.s(times.min()!))–\(Self.s(times.max()!)))")
                let args = Self.ranges(started.map(\.args))
                if !args.isEmpty { parts[parts.count - 1] += ": " + args }
            }
            if !carried.isEmpty {
                let shown = carried.prefix(3).map { n -> String in
                    var current: [String: String] = Dictionary(n.args.map { ($0.key, $0.value) }, uniquingKeysWith: { $1 })
                    for s in n.sets where s.time < from { current[s.key] = s.value }
                    let keys = n.args.map(\.key).filter { $0 != "gate" }.prefix(6)
                    return "node \(n.id) from \(Self.s(n.start))" + (keys.isEmpty ? "" : " (" + keys.map { "\($0) \(current[$0] ?? "")" }.joined(separator: ", ") + ")")
                }
                parts.append("\(carried.count) still running from before" + (gate ? " (gate not released)" : "") + ": "
                             + shown.joined(separator: "; ") + (carried.count > 3 ? "; +\(carried.count - 3) more" : ""))
            }
            if !sets.isEmpty {
                let grouped = Dictionary(grouping: sets, by: \.key).sorted { $0.key < $1.key }
                parts.append("set " + grouped.prefix(6).map { key, list in
                    let values = list.sorted { $0.time < $1.time }
                    return "\(key) " + (values.count == 1 ? "\(Self.n(values[0].value)) at \(Self.s(values[0].time))"
                                        : "\(Self.n(values.first!.value)) → \(Self.n(values.last!.value)) (\(values.count)×, \(Self.s(values.first!.time))–\(Self.s(values.last!.time)))")
                }.joined(separator: ", "))
            }
            if !released.isEmpty || !freed.isEmpty { parts.append(ends(released: released.count, freed: freed.count)) }
            // what started or changed in the window first, then what runs on from before
            let weight = started.isEmpty && sets.isEmpty ? carried.count : 1_000_000 + started.count + sets.count
            rows.append(Row(def: def, weight: weight, line: "\\\(def): " + parts.joined(separator: "; ")))
        }
        rows.sort { $0.weight != $1.weight ? $0.weight > $1.weight : $0.def < $1.def }

        var out = [String(format: "Server messages the patch sent in %.2f–%.2f s: %d.", from, to, inWindow)]
        if rows.allSatisfy({ $0.weight == 0 }) { out.append("Nothing sounds in this window: no synth started, none still running from before.") }
        out += rows.prefix(maxDefs).map { "  " + $0.line }
        if rows.count > maxDefs { out.append("  … \(rows.count - maxDefs) more SynthDefs") }
        if plumbing > 0 { out.append("  (and \(plumbing) of the class library's routing synths, system_link_*)") }
        if !stopped.isEmpty {
            out.append("Not in this window (last started): " + stopped.sorted { $0.last > $1.last }.prefix(12)
                .map { "\\\($0.def) \(Self.s($0.last))" }.joined(separator: ", ") + (stopped.count > 12 ? ", …" : ""))
        }
        let busLines = buses.sorted { $0.key < $1.key }.compactMap { bus, values -> String? in
            let inside = values.filter { $0.time >= from && $0.time <= to }
            guard !inside.isEmpty else { return nil }
            let before = values.last { $0.time < from }.map { Self.n($0.value) + " → " } ?? ""
            return "bus \(bus) " + before + inside.map { Self.n($0.value) }.suffix(4).joined(separator: ", ")
                + " (\(Self.s(inside.first!.time))" + (inside.count > 1 ? "–\(Self.s(inside.last!.time))" : "") + ")"
        }
        if !busLines.isEmpty { out.append("Control buses set (c_set): " + busLines.prefix(10).joined(separator: "; ")) }
        return out.joined(separator: "\n")
    }

    func ends(released: Int, freed: Int) -> String {
        [released > 0 ? "\(released) released (gate 0)" : nil, freed > 0 ? "\(freed) freed" : nil]
            .compactMap { $0 }.joined(separator: ", ") + " in the window"
    }

    /// Each control's values across synths: `amp 0.04–0.09, buf 3–8, out 20`.
    static func ranges(_ args: [[(key: String, value: String)]], maxKeys: Int = 8) -> String {
        var keys: [String] = []
        var values: [String: [String]] = [:]
        for list in args { for (k, v) in list where k != "gate" {
            if values[k] == nil { keys.append(k) }
            values[k, default: []].append(v)
        } }
        return keys.prefix(maxKeys).map { k -> String in
            let vs = values[k]!
            let numbers = vs.compactMap(Double.init)
            if numbers.count == vs.count, let lo = numbers.min(), let hi = numbers.max() {
                return lo == hi ? "\(k) \(n(lo))" : "\(k) \(n(lo))–\(n(hi))"
            }
            var distinct: [String] = []
            for v in vs where !distinct.contains(v) { distinct.append(v) }
            return "\(k) " + distinct.prefix(3).joined(separator: "/") + (distinct.count > 3 ? "/…" : "")
        }.joined(separator: ", ") + (keys.count > maxKeys ? ", …" : "")
    }

    static func s(_ t: Double) -> String { String(format: "%.2f s", t) }
    static func n(_ v: Double) -> String {
        if v == v.rounded(), abs(v) < 1e9 { return String(Int(v)) }
        return String(format: "%.4g", v)
    }
    static func n(_ v: String) -> String { Double(v).map { n($0) } ?? v }
}

/// What the patch posted while `PatchRender.runCode` ran it: in setup, and
/// in the piece, under the cue each line was posted in (the render's clock
/// posts a mark as it passes each cue). Pondside's own lines and the errors
/// (reported apart) are left out; a line repeated in a row is kept once
/// with a count.
public struct Posts: Sendable {
    public var setup: [String] = []
    /// Each section: the mark it follows ("cue 26 · 238.95 s", or "" before
    /// the first), and its lines.
    public var piece: [(label: String, lines: [String])] = []

    public static let markPrefix = "PONDSIDE-NRT @ "

    public init(output: String) {
        var phase = 0   // 0 before setup, 1 setup, 2 the piece
        for raw in output.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == PatchRender.setupMarker { phase = 1; continue }
            if line.hasPrefix(PatchRender.startedMarker) { phase = 2; piece = [("", [])]; continue }
            if line.hasPrefix(PatchRender.doneMarker) { break }
            guard phase > 0 else { continue }
            if phase == 2, line.hasPrefix(Self.markPrefix) {
                piece.append((String(line.dropFirst(Self.markPrefix.count)), []))
                continue
            }
            // sclang's own log lines ("2026-11-12 09:06:09.442 sclang[18485:…] …")
            if line.range(of: #"^\d{4}-\d\d-\d\d \S+ sclang\["#, options: .regularExpression) != nil { continue }
            guard !line.isEmpty, !line.hasPrefix("PONDSIDE-NRT"), !line.hasPrefix("ERROR"), !line.hasPrefix(PatchContract.readyMarker) else { continue }
            if phase == 1 { setup.append(line) } else { piece[piece.count - 1].lines.append(line) }
        }
        piece.removeAll { $0.lines.isEmpty }
    }

    public var isEmpty: Bool { setup.isEmpty && piece.isEmpty }

    /// For the agent, at most `limit` lines: the setup's first ones, then
    /// the piece's, nearest the end of the run (the cue's window) first. A
    /// line posted several times in a section is shown once, with a count.
    public func describe(limit: Int = 60) -> String {
        func distinct(_ lines: [String]) -> [String] {
            var order: [String] = [], counts: [String: Int] = [:]
            for l in lines { if counts[l] == nil { order.append(l) }; counts[l, default: 0] += 1 }
            return order.map { counts[$0]! > 1 ? "\($0)  (×\(counts[$0]!))" : $0 }
        }
        var out: [String] = []
        let setupLines = distinct(setup)
        if !setupLines.isEmpty {
            let keep = min(setupLines.count, max(5, limit / 5))
            out.append("Posted in setup:")
            out += setupLines.prefix(keep).map { "  " + $0 }
            if setupLines.count > keep { out.append("  … \(setupLines.count - keep) more lines") }
        }
        var budget = max(8, limit - out.count)
        var sections: [[String]] = []
        var left = 0
        for section in piece.reversed() {
            var lines = distinct(section.lines)
            guard budget > 1 else { left += lines.count; continue }
            var dropped = 0
            if lines.count > budget - 1 { dropped = lines.count - (budget - 1); lines = Array(lines.prefix(budget - 1)) }
            sections.insert([section.label.isEmpty ? "  at the start:" : "  after \(section.label):"]
                            + lines.map { "    " + $0 } + (dropped > 0 ? ["    … \(dropped) more lines"] : []), at: 0)
            budget -= lines.count + 1
        }
        if !sections.isEmpty {
            out.append("Posted in the piece:" + (left > 0 ? " (\(left) earlier lines left out)" : ""))
            out += sections.flatMap { $0 }
        }
        return out.joined(separator: "\n")
    }
}

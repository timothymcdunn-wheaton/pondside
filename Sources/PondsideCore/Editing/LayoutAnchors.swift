/// Keeps an evaluated layout voice's anchors in step with its source.
///
/// Make Score Pondside-Ready turns a voice of skips and marks (cues,
/// effect names) whose length LilyPond had to evaluate into
/// `\pondsideLayout #'( anchors ) \pondsideTimeline { … }`: one anchor per
/// skip or rest, naming its written length and the bar moments it spans.
/// An edit that adds, splits or removes a skip there (`q` adds a cue by
/// splitting one) must rewrite the anchors too, or LilyPond refuses the
/// layout. Skips the edit left alone keep their anchors; the changed ones
/// share the span the old ones covered, in proportion to their written
/// lengths, so a cue placed a quarter of the way into a skip lands a
/// quarter of the way into the time that skip stood for.
extension StructuralEditing {
    struct LayoutAnchor {
        var kind: String
        var written: LensFraction
        /// The slot's length when LilyPond evaluated it: the runtime scales
        /// `written` by (end − start) / effective.
        var effective: LensFraction
        var start: LensFraction
        var end: LensFraction
        /// The anchor as written, kept verbatim when its skip is unchanged.
        var raw: String?
    }

    /// The replacements, in `before`'s offsets, of the anchor lists of
    /// every layout block whose music `after` changed. Empty when nothing
    /// needs it, or when the anchors can't be read (then nothing is guessed).
    public static func layoutAnchorEdits(before: SyntaxTree, after: SyntaxTree, root: SyntaxTree) -> [TextEdit] {
        let old = layoutRegions(in: before), new = layoutRegions(in: after)
        guard !old.isEmpty, old.count == new.count, let bars = barTimeline(root) else { return [] }
        var edits: [TextEdit] = []
        for (o, n) in zip(old, new) where before.string(o.body) != after.string(n.body) {
            guard let list = anchorList(before, o), let anchors = parseAnchors(before.string(list), bars: bars),
                  let rewritten = reanchor(before: before, old: o, after: after, new: n, anchors: anchors, bars: bars)
            else { continue }
            edits.append(TextEdit(list, rewritten))
        }
        return edits
    }

    /// `layoutAnchorEdits` in `after`'s offsets, to apply to `after` (and
    /// map offsets in it through). The anchor lists sit before the music
    /// they describe, so an edit to the music never moves its own list.
    public static func layoutAnchorEditsInAfter(before: SyntaxTree, after: SyntaxTree, root: SyntaxTree) -> [TextEdit] {
        let edits = layoutAnchorEdits(before: before, after: after, root: root)
        guard !edits.isEmpty else { return [] }
        let old = layoutRegions(in: before), new = layoutRegions(in: after)
        return edits.compactMap { e in
            guard let k = old.firstIndex(where: { $0.invocation.contains(e.range.lowerBound) }) else { return nil }
            let shift = new[k].invocation.lowerBound - old[k].invocation.lowerBound
            return TextEdit((e.range.lowerBound + shift)..<(e.range.upperBound + shift), e.replacement)
        }
    }

    /// The bars in score order, each with its start and length (whole notes).
    struct BarSpan { var name: String; var start: LensFraction; var length: LensFraction }

    static func barTimeline(_ root: SyntaxTree) -> [BarSpan]? {
        // `pondsideTimeline = #(… '(pondsideBarA pondsideBarB …))`: the last `'(` list.
        let children = root.root.children
        guard let i = children.firstIndex(where: { node in
            node.kind == .assignment && node.children.first.map { root.string($0.range) } == "pondsideTimeline"
        }), let value = children.dropFirst(i + 1).first(where: { !$0.kind.isTrivia }), value.kind == .scheme else { return nil }
        let scheme = Array(root.string(value.range))
        var open: Int?
        for j in scheme.indices.dropLast() where scheme[j] == "'" && scheme[j + 1] == "(" { open = j + 2 }
        guard let open, let close = scheme[open...].firstIndex(of: ")") else { return nil }
        let names = scheme[open..<close].split(whereSeparator: { $0 == " " || $0 == "\n" }).map { String($0) }
        let times = times(in: root)
        var cursor = LensFraction.zero
        var result: [BarSpan] = []
        for name in names {
            guard let time = times[name] else { return nil }
            result.append(BarSpan(name: name, start: cursor, length: time.wholeNotes))
            cursor = cursor + time.wholeNotes
        }
        return result
    }

    /// The `#'( … )` Scheme node of a layout block.
    private static func anchorList(_ tree: SyntaxTree, _ region: LayoutRegion) -> Range<Int>? {
        var found: Range<Int>?
        tree.root.forEachNode { node in
            guard found == nil, node.kind == .scheme, node.range.lowerBound >= region.invocation.lowerBound,
                  node.range.upperBound <= region.body.lowerBound else { return }
            found = node.range
        }
        guard let r = found, tree.string(r).hasPrefix("#'(") else { return nil }
        return r
    }

    private static func fraction(_ s: Substring) -> LensFraction? {
        let parts = s.split(separator: "/")
        guard let n = Int(parts[0]) else { return nil }
        if parts.count == 1 { return LensFraction(n) }
        guard parts.count == 2, let d = Int(parts[1]), d != 0 else { return nil }
        return LensFraction(n, d)
    }

    /// `(SkipEvent 19/2 19/2 (pondsideBarA . 0) (pondsideBarA . 19/27))`, each.
    static func parseAnchors(_ text: String, bars: [BarSpan]) -> [LayoutAnchor]? {
        let index = Dictionary(bars.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        // The top-level `( … )` groups inside `#'( … )`.
        let chars = Array(text.dropFirst(3).dropLast())
        var groups: [String] = []
        var depth = 0, start = 0
        for (i, c) in chars.enumerated() {
            if c == "(" { if depth == 0 { start = i }; depth += 1 }
            if c == ")" { depth -= 1; if depth == 0 { groups.append(String(chars[start...i])) } }
            guard depth >= 0 else { return nil }
        }
        var result: [LayoutAnchor] = []
        for raw in groups {
            // kind written effective name . f name . f
            let t = raw.replacingParens.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
            guard t.count == 9, t[4] == ".", t[7] == ".", let a = index[String(t[3])], let b = index[String(t[6])],
                  let w = fraction(t[1]), let e = fraction(t[2]), let fa = fraction(t[5]), let fb = fraction(t[8]) else { return nil }
            result.append(LayoutAnchor(kind: String(t[0]), written: w, effective: e,
                                       start: a.start + fa * a.length, end: b.start + fb * b.length, raw: raw))
        }
        return result
    }

    private struct LayoutSlot { var event: Int; var kind: String; var written: LensFraction }

    /// The skips and rests of a layout body, in order, with written lengths.
    private static func slots(_ tree: SyntaxTree, _ body: Range<Int>) -> [LayoutSlot]? {
        let context = LensContextScanner.scan(tree, block: body)
        var result: [LayoutSlot] = []
        for (i, e) in tree.events.enumerated() where body.contains(e.range.lowerBound) && e.kind != .lyric {
            let kind: String
            switch e.kind {
            case .spacer: kind = "SkipEvent"
            case .rest: kind = "RestEvent"
            case .multiMeasureRest: kind = "MultiMeasureRestMusic"
            default: return nil
            }
            result.append(LayoutSlot(event: i, kind: kind, written: duration(e, in: tree, context: context)))
        }
        return result
    }

    private static func reanchor(before: SyntaxTree, old o: LayoutRegion, after: SyntaxTree, new n: LayoutRegion,
                                 anchors: [LayoutAnchor], bars: [BarSpan]) -> String? {
        guard let oldSlots = slots(before, o.body), oldSlots.count == anchors.count, let newSlots = slots(after, n.body) else { return nil }
        // The skips the edit left alone: from the front, those whose bytes
        // up to their end are unchanged; from the back, likewise to the end.
        let ob = Array(before.bytes[o.body]), nb = Array(after.bytes[n.body])
        var p = 0
        while p < ob.count, p < nb.count, ob[p] == nb[p] { p += 1 }
        var q = 0
        while q < ob.count, q < nb.count, ob[ob.count - 1 - q] == nb[nb.count - 1 - q] { q += 1 }
        let shorter = min(oldSlots.count, newSlots.count)
        var op = 0
        while op < shorter {
            let a = before.events[oldSlots[op].event].range, b = after.events[newSlots[op].event].range
            guard a.upperBound - o.body.lowerBound <= p, a.upperBound - o.body.lowerBound == b.upperBound - n.body.lowerBound else { break }
            op += 1
        }
        var os = 0
        while os < shorter - op {
            let a = before.events[oldSlots[oldSlots.count - 1 - os].event].range
            let b = after.events[newSlots[newSlots.count - 1 - os].event].range
            guard o.body.upperBound - a.lowerBound <= q, o.body.upperBound - a.lowerBound == n.body.upperBound - b.lowerBound else { break }
            os += 1
        }
        let np = op, ns = os
        // The time the changed skips stood for.
        let middle = anchors[op..<(anchors.count - os)]
        // Nothing replaced (a cue inserted): the moment of the skip that follows, else the one before's end.
        let from = middle.first?.start ?? (anchors.indices.contains(op) ? anchors[op].start : op > 0 ? anchors[op - 1].end : .zero)
        let changed = newSlots[np..<(newSlots.count - ns)]
        let total = changed.reduce(LensFraction.zero) { $0 + $1.written }
        // Music added after the voice's last skip (`q` past its end writes
        // `s4*3 s4*0\ecue "42"`) stands for its written time from that end,
        // not for none: else the new cue falls on the voice's last moment.
        let appended = middle.isEmpty && op == anchors.count
        let to = middle.last?.end ?? (appended ? from + total : from)
        // Evaluated length per written length, from the skips replaced (1 for a plain skip).
        let oldWritten = middle.reduce(LensFraction.zero) { $0 + $1.written }
        let oldEffective = middle.reduce(LensFraction.zero) { $0 + $1.effective }
        let ratio = oldWritten.isZero || oldEffective.isZero ? LensFraction(1) : oldEffective / oldWritten
        var cursor = LensFraction.zero
        var result = Array(anchors[..<op])
        for slot in changed {
            let a = total.isZero ? from : from + (to - from) * (cursor / total)
            cursor = cursor + slot.written
            let b = total.isZero ? from : from + (to - from) * (cursor / total)
            result.append(LayoutAnchor(kind: slot.kind, written: slot.written, effective: slot.written * ratio, start: a, end: b, raw: nil))
        }
        result += anchors[(anchors.count - os)...]
        let lines = result.map { anchor in
            anchor.raw ?? "(\(anchor.kind) \(text(anchor.written)) \(text(anchor.effective)) \(point(anchor.start, bars, end: false)) \(point(anchor.end, bars, end: true)))"
        }
        return "#'(\n    " + lines.joined(separator: "\n    ") + "\n  )"
    }

    /// The time each skip or rest of the layout voices in `range` stands
    /// for, by event index, in whole notes from the score's start: where
    /// LilyPond plays it, whatever its written length. Unmetered entry can
    /// change a bar's meter and leave a layout skip there written at the old
    /// length (`s4*7` for a 3/4 bar); the anchors still say where it falls.
    /// Empty where there are no layouts or their anchors can't be read.
    static func layoutSpans(in tree: SyntaxTree, within range: Range<Int>, root: SyntaxTree) -> [Int: (start: LensFraction, end: LensFraction)] {
        guard let bars = barTimeline(root) else { return [:] }
        var spans: [Int: (start: LensFraction, end: LensFraction)] = [:]
        for region in layoutRegions(in: tree) where range.contains(region.body.lowerBound) {
            guard let list = anchorList(tree, region), let anchors = parseAnchors(tree.string(list), bars: bars),
                  let slots = slots(tree, region.body), slots.count == anchors.count else { continue }
            for (slot, anchor) in zip(slots, anchors) { spans[slot.event] = (anchor.start, anchor.end) }
        }
        return spans
    }

    private static func text(_ f: LensFraction) -> String { "\(f.numerator)/\(f.denominator)" }

    /// `(pondsideBarC . 1/4)`: a start at a barline names the next bar, an end the bar before.
    private static func point(_ t: LensFraction, _ bars: [BarSpan], end: Bool) -> String {
        if t.isZero || bars.isEmpty { return "(\(bars.first?.name ?? name(0)) . 0)" }
        for (i, bar) in bars.enumerated() {
            let barEnd = bar.start + bar.length
            if t < barEnd || (t == barEnd && (end || i == bars.count - 1)) {
                let f = (t - bar.start) / bar.length
                return f == LensFraction(1) ? "(\(bar.name) . 1)" : "(\(bar.name) . \(text(f)))"
            }
        }
        let last = bars[bars.count - 1]
        return "(\(last.name) . \(text((t - last.start) / last.length)))"
    }
}

extension StringProtocol {
    fileprivate var replacingParens: String {
        String(map { $0 == "(" || $0 == ")" ? " " : $0 })
    }
}

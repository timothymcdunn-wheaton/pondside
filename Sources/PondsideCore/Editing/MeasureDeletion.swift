/// Delete Bar (⌥⌫): shared bars taken out of the score, in every voice.
///
/// A bar is its shared definition in the root and one
/// `\pondsideMeasure \pondsideBarX { … }` in each voice. Deleting it removes
/// both, as minimal edits; nothing else is renamed or re-printed:
///
/// - Every other note keeps its pitch and duration. The first note after
///   the bar in a `\relative` chain, or one inheriting its duration from
///   the bar, is respelled exactly as Delete respells it for a note.
/// - What the bar set still holds after it: its last `\clef` and `\key`
///   move into the voice's next bar; a break that ended it moves to the bar
///   before, so the bar that followed still starts its system (or page); a
///   final `\bar "|."` moves to the new last bar; `\barNumberCheck`s count down.
/// - A graphic with one end in the bar loses the other end too.
/// - Layout voices keep their skips (the anchors count them). Anchors
///   naming a deleted bar move to its barline, so a slot inside it takes
///   no time and one across it shrinks by its length; what happens in the
///   bar (post-events, `<>` dynamics, cues, graphics, tempos) goes.
///   `pondsideTimeline` drops the bar.
/// - A `\pondsideSpace` outside the deleted bars that measures one of them
///   is refused: its length would be undefined. DESIGN.md §18.
extension StructuralEditing {
    /// Deletes the bars `names` from every voice and from the root's shared
    /// definitions. `validatingContract` as in `appendMeasure`.
    public static func deleteMeasures(_ names: [String], files: [File], root: String,
                                      validatingContract: Bool = true) throws -> [Change] {
        if validatingContract { try validate(files, root: root) }
        let doomed = Set(names)
        guard !doomed.isEmpty else { return [] }
        guard let source = files.first(where: { $0.id == root }) else { throw Failure("The root score is missing.") }
        let all = definitions(in: source.tree)
        let order = all.map(\.0)
        for name in doomed where !order.contains(name) { throw Failure("\(name) has no shared definition.") }
        let kept = order.filter { !doomed.contains($0) }
        guard !kept.isEmpty else { throw Failure("A score keeps at least one bar: add another before deleting this one.") }
        let lastDeleted = doomed.contains(order.last!)
        let newLast = kept.last!
        let tempoNames = tempoCommands(in: files)
        // The bars a voice starts with a tempo of its own (before its first note).
        var tempoBars = Set<String>()
        for file in files {
            for measure in measures(in: file.tree) where !tempoBars.contains(measure.name) {
                let first = file.tree.events.first { measure.body.contains($0.range.lowerBound) }?.range.lowerBound ?? measure.body.upperBound
                file.tree.root.forEachLeaf { leaf in
                    if leaf.kind == .command, leaf.range.lowerBound >= measure.body.lowerBound, leaf.range.upperBound <= first,
                       tempoNames.contains(file.tree.string(leaf.range)) { tempoBars.insert(measure.name) }
                }
            }
        }
        let barStarts = Dictionary((barTimeline(source.tree) ?? []).map { ($0.start, $0.name) }, uniquingKeysWith: { a, _ in a })

        var result: [Change] = []
        for file in files {
            let tree = file.tree
            var edits: [TextEdit] = []
            let doomedMeasures = measures(in: tree).filter { doomed.contains($0.name) }
            let removals = doomedMeasures.map { removalRange(of: $0, in: tree) }
            /// Text a removal takes: a replacement within it, or an
            /// insertion strictly inside it (one at its edge stays).
            func inside(_ r: Range<Int>) -> Bool {
                removals.contains { r.isEmpty ? ($0.lowerBound < r.lowerBound && r.lowerBound < $0.upperBound)
                                              : ($0.lowerBound <= r.lowerBound && r.upperBound <= $0.upperBound) }
            }
            func overlaps(_ r: Range<Int>) -> Bool {
                removals.contains { r.lowerBound < $0.upperBound && $0.lowerBound < r.upperBound }
            }
            if !doomedMeasures.isEmpty {
                // The music in the bars, as Delete removes notes: what it
                // changes outside them keeps the rest of the voice sounding.
                let events = tree.events.indices.filter { e in
                    doomedMeasures.contains { $0.body.contains(tree.events[e].range.lowerBound) }
                }
                if !events.isEmpty {
                    guard let deletion = ScoreEditor(tree).delete(events: events) else {
                        throw Failure("\(file.id): a deleted bar holds music other notes depend on (a \\relative start or a chord a later q repeats); edit it in Source.")
                    }
                    for edit in deletion.edits where !inside(edit.range) {
                        if !edit.range.isEmpty, overlaps(edit.range) {
                            throw Failure("\(file.id): the music around a deleted bar can't be kept as it sounds; edit it in Source.")
                        }
                        edits.append(edit)
                    }
                }
                edits += removals.map { TextEdit($0, "") }
            }
            // A clef or key set in deleted bars still holds after them: the
            // last of each moves to the start of the voice's next bar, unless
            // that bar sets its own.
            let editor = ScoreEditor(tree)
            let voiceMeasures = measures(in: tree)
            for (i, measure) in voiceMeasures.enumerated() where !doomed.contains(measure.name) && i > 0 && doomed.contains(voiceMeasures[i - 1].name) {
                let voice = LensBlockFinder.block(in: tree, at: measure.invocation.lowerBound)?.range
                var run: [Measure] = []
                var j = i - 1
                while j >= 0, doomed.contains(voiceMeasures[j].name),
                      voice.map({ $0.contains(voiceMeasures[j].invocation.lowerBound) }) ?? true { run.insert(voiceMeasures[j], at: 0); j -= 1 }
                guard !run.isEmpty else { continue }
                let first = tree.events.indices.first { measure.body.contains(tree.events[$0].range.lowerBound) }
                var carried: [String] = []
                for keyword in ["\\clef", "\\key"] {
                    var last: String?
                    tree.root.forEachLeaf { leaf in
                        guard leaf.kind == .command, tree.string(leaf.range) == keyword,
                              run.contains(where: { $0.body.contains(leaf.range.lowerBound) }),
                              let command = editor.musicCommand(at: leaf.range.lowerBound) else { return }
                        last = tree.string(command.range)
                    }
                    guard let last else { continue }
                    if let first, editor.commandStanding(keyword, before: first) != nil { continue }
                    carried.append(last)
                }
                if !carried.isEmpty { edits.append(.insert(" " + carried.joined(separator: " "), at: measure.body.lowerBound)) }
            }
            // The final barline goes to the new last bar of this voice.
            if lastDeleted {
                var ended = Set<Int>()
                for measure in doomedMeasures where trailingBars(in: tree, body: measure.body).contains(where: { $0.text == "\\bar \"|.\"" }) {
                    // The new last bar of the same voice (a file can hold several).
                    let voice = LensBlockFinder.block(in: tree, at: measure.invocation.lowerBound)?.range ?? 0..<tree.bytes.count
                    guard let last = measures(in: tree).last(where: { $0.name == newLast && voice.contains($0.invocation.lowerBound) }),
                          !tree.string(last.body).contains("\\bar \"|.\""), ended.insert(last.body.upperBound).inserted else { continue }
                    // After its music, before the spaces and the line break that close it.
                    var at = last.body.upperBound
                    while at > last.body.lowerBound, [0x20, 0x09, 0x0A].contains(tree.bytes[at - 1]) { at -= 1 }
                    edits.append(.insert(" \\bar \"|.\"", at: at))
                }
            }
            // A `\pondsideSpace` left behind must not measure a deleted bar.
            var spaceError: String?
            tree.root.forEachLeaf { leaf in
                guard spaceError == nil, leaf.kind == .command, tree.string(leaf.range) == "\\pondsideSpace", !overlaps(leaf.range) else { return }
                let after = tree.string(leaf.range.upperBound..<min(tree.bytes.count, leaf.range.upperBound + 64))
                let word = after.drop { $0 == " " || $0 == "\t" || $0 == "\n" }.prefix { $0 != " " && $0 != "\t" && $0 != "\n" }
                if word.hasPrefix("\\"), doomed.contains(String(word.dropFirst())) { spaceError = String(word.dropFirst()) }
            }
            if let spaceError {
                throw Failure("\(file.id): a \\pondsideSpace outside \(spaceError) measures its length; edit it in Source before deleting the bar.")
            }
            var taken: [Range<Int>] = []
            /// One more piece of text to remove, unless already going.
            func take(_ r: Range<Int>) {
                guard !overlaps(r), !taken.contains(where: { $0.overlaps(r) }) else { return }
                taken.append(r)
                let edit = editor.markRemoval(r)
                edits.append(edits.contains { $0.range.overlaps(edit.range) } ? TextEdit(r, "") : edit)
            }
            // A graphic cut in two by a deleted bar goes with it: the end
            // left behind would start or stop another one.
            let layouts = layoutRegions(in: tree)
            for leaf in graphicStarts(in: tree) where !layouts.contains(where: { $0.body.contains(leaf.lowerBound) }) {
                guard let graphic = editor.graphic(at: leaf.lowerBound), let stop = graphic.stop else { continue }
                if overlaps(graphic.start) != overlaps(stop) { take(graphic.start); take(stop) }
            }
            // A layout voice's skips stay (its anchors count them), but what
            // happens in the deleted bars goes: its cues, and the graphics
            // that start there and end there or at its barline.
            if !layouts.isEmpty, let bars = barTimeline(source.tree) {
                var runs: [(start: LensFraction, end: LensFraction)] = []
                for bar in bars where doomed.contains(bar.name) {
                    if let last = runs.last, last.end == bar.start { runs[runs.count - 1].end = bar.start + bar.length }
                    else { runs.append((bar.start, bar.start + bar.length)) }
                }
                for region in layouts where !overlaps(region.invocation) {
                    // Its skips and rests, one per anchor, and the `<>` that
                    // carry dynamics between them. Anchors that can't be read:
                    // the bar's layout collapses to its barline instead.
                    guard let list = anchorList(tree, region), let anchors = parseAnchors(tree.string(list), bars: bars) else { continue }
                    let events = tree.events.indices.filter { region.body.contains(tree.events[$0].range.lowerBound) && tree.events[$0].kind != .lyric }
                    let slots = events.filter { [.spacer, .rest, .multiMeasureRest].contains(tree.events[$0].kind) }
                    guard !slots.isEmpty, !anchors.isEmpty,
                          events.allSatisfy({ slots.contains($0) || isEmptyChord(tree.events[$0]) }) else { continue }
                    // Skips pair with anchors from the front and from the back
                    // while kind and written length agree: a function that
                    // makes skips of its own (`\playAccel`) leaves those between unknown.
                    let context = LensContextScanner.scan(tree, block: region.body)
                    func kind(_ e: Int) -> String {
                        switch tree.events[e].kind { case .rest: "RestEvent"; case .multiMeasureRest: "MultiMeasureRestMusic"; default: "SkipEvent" }
                    }
                    func same(_ e: Int, _ anchor: LayoutAnchor) -> Bool {
                        kind(e) == anchor.kind && duration(tree.events[e], in: tree, context: context) == anchor.written
                    }
                    var at: [Int: LensFraction] = [:]
                    var front = 0
                    while front < min(slots.count, anchors.count), same(slots[front], anchors[front]) {
                        at[slots[front]] = anchors[front].start
                        front += 1
                    }
                    var back = 0
                    while back < min(slots.count, anchors.count) - front,
                          same(slots[slots.count - 1 - back], anchors[anchors.count - 1 - back]) {
                        at[slots[slots.count - 1 - back]] = anchors[anchors.count - 1 - back].start
                        back += 1
                    }
                    // A `<>` happens where the next skip starts.
                    for e in events where !slots.contains(e) {
                        if let next = slots.first(where: { $0 > e }) { at[e] = at[next] }
                        else if back > 0 || front == slots.count { at[e] = anchors.last!.end }
                    }
                    // A cue or a span's start or stop is a post-event: LilyPond
                    // hangs it on the event before it (`s4 \startArrow`), even
                    // across spaces or a bar check. Nil where the time is unknown.
                    func moment(_ offset: Int) -> LensFraction? {
                        at[events.last(where: { tree.events[$0].range.lowerBound < offset }) ?? events[0]]
                    }
                    func run(startingAt t: LensFraction?) -> (start: LensFraction, end: LensFraction)? {
                        guard let t else { return nil }
                        return runs.first { $0.start <= t && t < $0.end }
                    }
                    for e in events where run(startingAt: at[e]) != nil {
                        if slots.contains(e) { tree.events[e].postEvents.forEach(take) } else { take(tree.events[e].range) }
                    }
                    // A tempo set in the deleted bars would meet the next bar's
                    // at the barline: they go, but for the last, when nothing
                    // sets a tempo there, so the tempo in force carries on.
                    var tempos: [(range: Range<Int>, at: LensFraction)] = []
                    tree.root.forEachLeaf { leaf in
                        guard leaf.kind == .command, region.body.contains(leaf.range.lowerBound),
                              !events.contains(where: { tree.events[$0].range.contains(leaf.range.lowerBound) }),
                              let range = tempoCommand(at: leaf, in: tree, tempoCommands: tempoNames) else { return }
                        let next = events.first { tree.events[$0].range.lowerBound >= range.upperBound }
                        if let t = next.map({ at[$0] }) ?? anchors.last?.end { tempos.append((range, t)) }
                    }
                    for r in runs {
                        let inside = tempos.filter { r.start <= $0.at && $0.at < r.end }
                        guard let last = inside.last else { continue }
                        let carries = !tempos.contains { $0.at == r.end } && !(barStarts[r.end].map(tempoBars.contains) ?? false)
                        for tempo in inside where !(carries && tempo.range == last.range) { take(tempo.range) }
                    }
                    for cue in tree.cues where region.body.contains(cue.command.lowerBound) && run(startingAt: moment(cue.command.lowerBound)) != nil {
                        take(cue.command)
                    }
                    for leaf in graphicStarts(in: tree) where region.body.contains(leaf.lowerBound) {
                        guard let graphic = editor.graphic(at: leaf.lowerBound),
                              let within = run(startingAt: moment(graphic.start.lowerBound)) else { continue }
                        if let stop = graphic.stop {
                            guard let end = moment(stop.lowerBound), end <= within.end else { continue }
                            take(stop)
                        }
                        take(graphic.start)
                    }
                }
            }
            // `\barNumberCheck #N` after the deleted bars: the bars renumber.
            tree.root.forEachLeaf { leaf in
                guard leaf.kind == .command, tree.string(leaf.range) == "\\barNumberCheck", !overlaps(leaf.range),
                      let bar = StructuralEditing.measure(in: tree, at: leaf.range.lowerBound)?.name,
                      let position = order.firstIndex(of: bar) else { return }
                let earlier = order[..<position].filter { doomed.contains($0) }.count
                guard earlier > 0 else { return }
                var i = leaf.range.upperBound
                while i < tree.bytes.count, [0x20, 0x09, 0x0A].contains(tree.bytes[i]) { i += 1 }
                guard i < tree.bytes.count, tree.bytes[i] == UInt8(ascii: "#") else { return }
                var j = i + 1
                while j < tree.bytes.count, Lexer.isDigit(tree.bytes[j]) { j += 1 }
                guard j > i + 1, let n = Int(tree.string((i + 1)..<j)), n - earlier > 0 else { return }
                edits.append(TextEdit((i + 1)..<j, String(n - earlier)))
            }
            // Layout anchors naming a deleted bar move to its barline.
            for region in layouts where !overlaps(region.invocation) {
                let span = region.invocation.lowerBound..<region.body.lowerBound
                for name in doomed {
                    for anchor in anchors(to: name, in: tree.bytes, within: span) {
                        let position = order.firstIndex(of: name)!
                        let replacement: String
                        if let previous = order[..<position].last(where: { !doomed.contains($0) }) {
                            replacement = "(\(previous) . 1)"
                        } else {
                            replacement = "(\(order[(position + 1)...].first { !doomed.contains($0) }!) . 0)"
                        }
                        edits.append(TextEdit(anchor.range, replacement))
                    }
                }
            }
            if file.id == root { edits += try definitionEdits(doomed: doomed, all: all, kept: kept, tree: tree) }
            if !edits.isEmpty {
                guard edits.isNonOverlapping else { throw Failure("\(file.id): the deletion's changes overlap; edit it in Source.") }
                result.append(Change(file: file.id, edits: edits))
            }
        }
        return result
    }

    /// The commands that set a tempo: `\tempo`, and the score's own whose
    /// definition uses it (`playTempo = … \tempo 4 = #bpm …`).
    static func tempoCommands(in files: [File]) -> Set<String> {
        var result: Set<String> = ["\\tempo"]
        for file in files {
            let children = file.tree.root.children
            for (i, child) in children.enumerated() where child.kind == .assignment {
                guard let name = child.children.first.map({ file.tree.string($0.range) }),
                      let value = children.dropFirst(i + 1).first(where: { !$0.kind.isTrivia }) else { continue }
                let text = file.tree.string(value.range)
                if text.contains("\\tempo") || text.contains("tempoWholesPerMinute") { result.insert("\\" + name) }
            }
        }
        return result
    }

    /// A tempo command at `leaf` with its arguments: `\tempo` as a tempo
    /// mark reads it, the score's own with the numbers, strings and Scheme after it.
    static func tempoCommand(at leaf: SyntaxNode, in tree: SyntaxTree, tempoCommands: Set<String>) -> Range<Int>? {
        let name = tree.string(leaf.range)
        guard tempoCommands.contains(name) else { return nil }
        if name == "\\tempo" { return ScoreEditor(tree).tempoMark(at: leaf.range.lowerBound) }
        var end = leaf.range.upperBound
        var following: [SyntaxNode] = []
        tree.root.forEachLeaf { if $0.range.lowerBound >= end, $0.range.lowerBound < end + 64, !$0.kind.isTrivia { following.append($0) } }
        for next in following {
            guard [.number, .string, .hash, .schemeText].contains(next.kind) else { break }
            end = next.range.upperBound
        }
        return leaf.range.lowerBound..<end
    }

    /// Every graphic start command (`\startGraphic`, `\startBox` …) in the file.
    static func graphicStarts(in tree: SyntaxTree) -> [Range<Int>] {
        let editor = ScoreEditor(tree)
        var result: [Range<Int>] = []
        tree.root.forEachLeaf { leaf in
            if leaf.kind == .command, editor.graphicCommand(leaf) == .start { result.append(leaf.range) }
        }
        return result
    }

    /// The bars from the one holding `first` to the one holding `last`, in
    /// score order: what a selection across bars deletes.
    public static func names(from first: String, through last: String, in root: SyntaxTree) -> [String] {
        let order = names(in: root)
        guard let a = order.firstIndex(of: first), let b = order.firstIndex(of: last) else { return [] }
        return Array(order[min(a, b)...max(a, b)])
    }

    /// The root's definitions without the deleted bars; the breaks that
    /// ended them move to the bar before; the timeline drops them.
    private static func definitionEdits(doomed: Set<String>, all: [(String, SyntaxNode)], kept: [String],
                                        tree: SyntaxTree) throws -> [TextEdit] {
        var edits: [TextEdit] = []
        let children = tree.root.children
        for (name, value) in all where doomed.contains(name) {
            guard let assignment = children.last(where: { $0.kind == .assignment && $0.range.upperBound <= value.range.lowerBound
                    && $0.children.first.map({ tree.string($0.range) }) == name }) else { throw Failure("\(name) has no shared definition.") }
            var start = assignment.range.lowerBound
            var end = value.range.upperBound
            // One definition per line: take its line break along.
            if start > 0, tree.bytes[start - 1] == 0x0A { start -= 1 }
            else if end < tree.bytes.count, tree.bytes[end] == 0x0A { end += 1 }
            edits.append(TextEdit(start..<end, ""))
        }
        // A run of deleted bars between `previous` and a kept bar: the
        // run's last break now ends `previous`, the stronger break winning.
        for (i, entry) in all.enumerated() where !doomed.contains(entry.0) {
            var j = i + 1
            while j < all.count, doomed.contains(all[j].0) { j += 1 }
            // The run's last bar ended where the next kept bar begins.
            guard j > i + 1, j < all.count, let moved = breakIn(tree, node: all[j - 1].1) else { continue }
            let own = breakIn(tree, node: entry.1)
            guard own == nil || (own == "\\break" && moved == "\\pageBreak"),
                  let meter = time(in: tree, name: entry.0) else { continue }
            let text = definition(name: entry.0, time: meter, breakCommand: moved)
            edits.append(TextEdit(entry.1.range, String(text.dropFirst(entry.0.utf8.count + 3))))
        }
        if isInterpreted(tree),
           let index = children.firstIndex(where: { $0.kind == .assignment && $0.children.first.map({ tree.string($0.range) }) == "pondsideTimeline" }),
           let value = children.dropFirst(index + 1).first(where: { !$0.kind.isTrivia }) {
            edits.append(TextEdit(children[index].range.lowerBound..<value.range.upperBound, timelineDefinition(names: kept)))
        }
        return edits
    }

    /// The text a deleted bar takes with it in a voice: its
    /// `\pondsideMeasure` invocation, the bar check after it, and the
    /// spaces (or, alone on its lines, the line) around it.
    static func removalRange(of measure: Measure, in tree: SyntaxTree) -> Range<Int> {
        let b = tree.bytes
        func blank(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 }
        var hi = measure.invocation.upperBound
        var probe = hi
        while probe < b.count, blank(b[probe]) { probe += 1 }
        if probe < b.count, b[probe] == UInt8(ascii: "|") { hi = probe + 1 }
        let lo = measure.invocation.lowerBound
        var s = lo
        while s > 0, blank(b[s - 1]) { s -= 1 }
        var e = hi
        while e < b.count, blank(b[e]) { e += 1 }
        let lineStart = s == 0 || b[s - 1] == 0x0A
        if lineStart, e == b.count || b[e] == 0x0A { return s..<min(b.count, e + 1) }
        // First on its line: what follows takes the line's start.
        if lineStart { return s..<e }
        // Keep one space between what was on either side.
        return s < lo ? s..<hi : lo..<e
    }
}

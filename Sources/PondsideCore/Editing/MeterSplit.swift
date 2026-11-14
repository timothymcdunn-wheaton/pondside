extension StructuralEditing {
    /// Bar `name` set to a meter shorter than its music. The music keeps its
    /// time: the barlines `time` puts inside the bar begin new bars after it,
    /// each in `time` but the last, which takes what is left (a 6/4 bar set
    /// to 4/4 becomes 4/4 + 2/4). Allowed only when every such barline falls
    /// between notes at the top level of every voice's body, never inside a
    /// note, tuplet or tremolo; otherwise `Overflow`, as before.
    public static func splitMeterChange(_ time: LensTime, measure name: String, files: [File], root: String) throws -> [Change] {
        guard let source = files.first(where: { $0.id == root }), isManaged(source.tree),
              let previous = self.time(in: source.tree, name: name) else { throw Failure("The shared measure definition is missing or invalid.") }
        let length = time.wholeNotes
        let total = previous.wholeNotes
        guard time.beats > 0, time.beatType > 0, length < total else { throw Overflow(file: root, measure: name, meter: time) }
        var barlines: [LensFraction] = []
        var at = length
        while at < total {
            barlines.append(at)
            at = at + length
        }
        guard barlines.count <= 999 else { throw Failure("Splitting this bar would make more than 999 bars.") }
        let remainder = total - barlines[barlines.count - 1]
        let timeless = TimelessCommands.names(in: files.map(\.tree))

        var projected = applying(try insertMeasures(after: name, count: barlines.count, time: time, files: files,
                                                    root: root, validatingContract: false), to: files)
        guard let rootIndex = projected.firstIndex(where: { $0.id == root }) else { throw Failure("The root score is missing.") }
        let order = names(in: projected[rootIndex].tree)
        guard let position = order.firstIndex(of: name), position + barlines.count < order.count else {
            throw Failure("The shared measure definition is missing or invalid.")
        }
        let added = Array(order[(position + 1)...(position + barlines.count)])
        let bars = [name] + added
        let lengths = Array(repeating: length, count: barlines.count) + [remainder]

        for f in projected.indices {
            let tree = projected[f].tree
            let all = measures(in: tree)
            var edits: [TextEdit] = []
            for (i, measure) in all.enumerated() where measure.name == name {
                let following = Array(all[(i + 1)...].prefix(added.count))
                guard following.map(\.name) == added else { throw Failure("\(projected[f].id): the new bars are missing after \(name).") }
                edits += try splitEdits(tree, measure: measure, into: following, barlines: barlines,
                                        file: projected[f].id, meter: time, timeless: timeless)
            }
            // Layout slots anchored inside the bar follow its music.
            for region in layoutRegions(in: tree) {
                let span = region.invocation.lowerBound..<region.body.lowerBound
                for anchor in anchors(to: name, in: tree.bytes, within: span) {
                    let at = anchor.at * total
                    let k = anchor.at == .one ? bars.count - 1 : (barlines.lastIndex(where: { !(at < $0) }).map { $0 + 1 } ?? 0)
                    let start = k == 0 ? LensFraction.zero : barlines[k - 1]
                    let fraction = (at - start) / lengths[k]
                    let text = fraction.denominator == 1 ? "\(fraction.numerator)" : "\(fraction.numerator)/\(fraction.denominator)"
                    edits.append(TextEdit(anchor.range, "(\(bars[k]) . \(text))"))
                }
            }
            guard !edits.isEmpty else { continue }
            guard edits.normalized.isNonOverlapping else { throw Failure("\(projected[f].id): the bar's music cannot be split safely.") }
            projected[f].tree = projected[f].parse(edits.apply(to: tree.text))
        }

        projected = applying(try changeMeter(time, measure: name, files: projected, root: root, validatingContract: false), to: projected)
        if remainder != length {
            let n = remainder * LensFraction(time.beatType)
            let meter = n.denominator == 1 ? LensTime(beats: n.numerator, beatType: time.beatType)
                                           : LensTime(beats: remainder.numerator, beatType: remainder.denominator)
            projected = applying(try changeMeter(meter, measure: added[added.count - 1], files: projected, root: root,
                                                 validatingContract: false), to: projected)
        }
        return minimalChanges(from: files, to: projected)
    }

    /// One voice's body of the bar, cut at `barlines` into `following`
    /// (the empty bars `insertMeasures` made). Bars past the voice's music
    /// keep their elastic spacer; a full-bar rest gives each its own.
    static func splitEdits(_ tree: SyntaxTree, measure: Measure, into following: [Measure], barlines: [LensFraction],
                           file: String, meter: LensTime, timeless: Set<String>) throws -> [TextEdit] {
        let body = measure.body
        let overflow = Overflow(file: file, measure: measure.name, meter: meter)
        let context = LensContextScanner.scan(tree, block: body, timeless: timeless)
        guard !needsInterpreter(in: tree, body: body, timeless: timeless) else {
            throw Failure("\(file): this bar's music comes from a function, so it can't be split into new bars. Edit its timing in Source.")
        }
        guard context.unsupported.allSatisfy({ $0 == "markup" }), context.custom.isEmpty else { throw overflow }
        let members = tree.events.indices.filter { body.contains(tree.events[$0].range.lowerBound) }
        func filler(_ bar: Measure) -> Range<Int>? {
            tree.events.first { bar.body.contains($0.range.lowerBound) && $0.kind == .spacer }?.range
        }
        if members.count == 1, tree.events[members[0]].kind == .multiMeasureRest, tree.events[members[0]].postEvents.isEmpty {
            return following.compactMap { bar in filler(bar).map { TextEdit($0, "R1") } }
        }
        var node: SyntaxNode?
        let braces = (body.lowerBound - 1)..<(body.upperBound + 1)
        tree.root.forEachNode { if $0.kind == .sequential && $0.range == braces { node = $0 } }
        guard let node else { throw overflow }
        let children = node.children.filter { !$0.kind.isTrivia && $0.kind != .openBrace && $0.kind != .closeBrace }

        var timed: [(start: LensFraction, end: LensFraction, event: MusicEvent)] = []
        var onset = LensFraction.zero
        for index in members {
            let event = tree.events[index]
            let length = duration(event, in: tree, context: context)
            if length > .zero { timed.append((onset, onset + length, event)) }
            onset = onset + length
        }
        func end(_ event: MusicEvent) -> Int { max(event.range.upperBound, event.postEvents.map(\.upperBound).max() ?? 0) }

        var cuts: [Int] = []
        for barline in barlines where barline < onset {
            guard let last = timed.last(where: { $0.start < barline }), last.end == barline,
                  let child = children.first(where: { $0.range.contains(last.event.range.lowerBound) }),
                  timed.allSatisfy({ !child.range.contains($0.event.range.lowerBound) || !(barline < $0.end) }) else { throw overflow }
            var cut = max(child.range.upperBound, end(last.event))
            for other in children where other.range.lowerBound < cut { cut = max(cut, other.range.upperBound) }
            if let next = timed.first(where: { !($0.start < barline) }), next.event.range.lowerBound < cut { throw overflow }
            cuts.append(cut)
        }
        guard !cuts.isEmpty else { return [] }
        var close = body.upperBound
        while close > cuts[cuts.count - 1], [0x20, 0x09, 0x0A, 0x0D].contains(tree.bytes[close - 1]) { close -= 1 }

        var edits = [TextEdit(cuts[0]..<close, "")]
        for (j, cut) in cuts.enumerated() {
            let segment = cut..<(j + 1 < cuts.count ? cuts[j + 1] : close)
            var local: [TextEdit] = []
            // A bar's first note must not inherit its duration from the bar before.
            if let first = tree.events.first(where: { segment.contains($0.range.lowerBound) }), first.explicitDuration == nil {
                local.append(.insert(first.effectiveDuration.text, at: first.durationInsertion - segment.lowerBound))
            }
            let text = String(decoding: local.apply(to: Array(tree.bytes[segment])), as: UTF8.self)
            let trimmed = text.drop(while: \.isWhitespace).reversed().drop(while: \.isWhitespace).reversed()
            guard let target = filler(following[j]) else { throw overflow }
            edits.append(TextEdit(target, String(trimmed)))
        }
        return edits
    }

    static func applying(_ changes: [Change], to files: [File]) -> [File] {
        files.map { file in
            let edits = changes.filter { $0.file == file.id }.flatMap(\.edits)
            guard !edits.isEmpty else { return file }
            var result = file
            result.tree = file.parse(edits.apply(to: file.tree.text))
            return result
        }
    }

    /// One minimal replacement per file that changed between the two revisions.
    static func minimalChanges(from before: [File], to after: [File]) -> [Change] {
        zip(before, after).compactMap { old, new in
            let text = old.tree.text
            guard text != new.tree.text, let difference = TextDiff.minimalReplacement(from: text, to: new.tree.text) else { return nil }
            let lower = OffsetConversion.utf8(fromUTF16: difference.location, in: text)
            let upper = OffsetConversion.utf8(fromUTF16: difference.location + difference.length, in: text)
            return Change(file: old.id, edits: [TextEdit(lower..<upper, difference.replacement)])
        }
    }
}

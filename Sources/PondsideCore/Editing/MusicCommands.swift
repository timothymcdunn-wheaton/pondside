/// Commands written in the music that the score can select and delete:
/// a key signature (`\key d \major`) and a breath mark (`\breathe`), which
/// LilyPond links to their command, a clef (`\clef bass`), which it does
/// not (Delete Clef removes the one before the selection), and a graphic
/// (`\startGraphic "id" #'(…)` … `\stopGraphic`, or a score's own
/// `\startRipples` … `\stopGraphic`), removed with its stop.
extension ScoreEditor {
    public struct MusicCommand: Sendable, Hashable {
        /// The command and its arguments.
        public var range: Range<Int>
        /// "Key signature", "Clef", "Breath mark", for the status bar.
        public var name: String
    }

    static let commandNames: [String: String] = [
        "\\key": "Key signature", "\\clef": "Clef", "\\breathe": "Breath mark",
    ]

    /// The `\key`, `\clef` or `\breathe` whose command holds `offset`, with
    /// its arguments: `\key` a pitch and a mode, `\clef` one name.
    public func musicCommand(at offset: Int) -> MusicCommand? {
        var leaves: [SyntaxNode] = []
        tree.root.forEachLeaf { leaf in
            if leaf.range.upperBound > offset, leaf.range.lowerBound < offset + 128, !leaf.kind.isTrivia { leaves.append(leaf) }
        }
        guard let first = leaves.first, first.kind == .command, first.range.contains(offset),
              let name = Self.commandNames[tree.string(first.range)] else { return nil }
        var end = first.range.upperBound
        switch tree.string(first.range) {
        case "\\clef":
            guard leaves.count > 1, [.string, .word, .pitchName].contains(leaves[1].kind) else { return nil }
            end = leaves[1].range.upperBound
        case "\\key":
            // The tonic (a pitch, perhaps with octave marks), then the mode.
            guard let mode = leaves.dropFirst().prefix(4).first(where: { $0.kind == .command }) else { return nil }
            end = mode.range.upperBound
        default:
            break
        }
        return MusicCommand(range: first.range.lowerBound..<end, name: name)
    }

    /// Removes the command at `offset` (`musicCommand(at:)`); the music
    /// around it is untouched, so it takes no time and moves nothing.
    public func removeMusicCommand(at offset: Int) -> ScoreEdit? {
        guard let command = musicCommand(at: offset) else { return nil }
        let edit = lineAwareRemoval(command.range)
        let next = events.firstIndex { $0.range.lowerBound >= command.range.upperBound }
        return ScoreEdit(name: "Delete \(command.name)", edits: [edit],
                         selectionAnchors: next.map { [[edit].mapOffset(events[$0].range.lowerBound)] } ?? [])
    }

    /// Removes the `\clef` (or other `keyword`) standing before `event`,
    /// as `insertCommand` would replace it: with nothing but other commands
    /// between it and the note. Nil when there is none.
    public func removeCommand(_ keyword: String, before eventIndex: Int) -> ScoreEdit? {
        guard let range = commandStanding(keyword, before: eventIndex),
              let command = musicCommand(at: range.lowerBound) else { return nil }
        let edit = lineAwareRemoval(command.range)
        return ScoreEdit(name: "Delete \(command.name)", edits: [edit],
                         selectionAnchors: [[edit].mapOffset(events[eventIndex].range.lowerBound)])
    }

    /// The `keyword` command in the run of commands right before `event`.
    public func commandStanding(_ keyword: String, before eventIndex: Int) -> Range<Int>? {
        guard events.indices.contains(eventIndex) else { return nil }
        let start = events[eventIndex].range.lowerBound
        let floor = events.indices.last { $0 < eventIndex }.map { events[$0].range.upperBound } ?? 0
        var leaves: [SyntaxNode] = []
        tree.root.forEachLeaf { leaf in
            if leaf.range.lowerBound >= floor, leaf.range.upperBound <= start { leaves.append(leaf) }
        }
        if let stop = leaves.lastIndex(where: { [.openBrace, .closeBrace, .barCheck, .openSimultaneous, .closeSimultaneous].contains($0.kind) }) {
            leaves.removeFirst(stop + 1)
        }
        return leaves.last { $0.kind == .command && tree.string($0.range) == keyword }?.range
    }

    // MARK: Graphics

    /// LilyPond's own `\start…`/`\stop…` commands, which are not graphics.
    static let builtinSpans: Set<String> = [
        "TrillSpan", "TextSpan", "Group", "Staff", "MeasureCount", "MeasureSpanner", "GraceMusic",
        "AcciaccaturaMusic", "AppoggiaturaMusic", "SlashedGraceMusic", "Cadenza", "PercentRepeat",
        "DynamicSpan", "GraceSlur",
    ]

    public struct GraphicSpan: Sendable, Hashable {
        /// The start command and its arguments (`\startGraphic "box" #'()`).
        public var start: Range<Int>
        /// Its stop command, when the voice has one.
        public var stop: Range<Int>?
    }

    /// The graphic whose start command holds `offset`: the command with the
    /// strings, numbers and Scheme after it, and the stop that ends it in
    /// the same voice (nested graphics counted).
    public func graphic(at offset: Int) -> GraphicSpan? {
        var leaves: [SyntaxNode] = []
        tree.root.forEachLeaf { leaf in
            if leaf.range.upperBound > offset, !leaf.kind.isTrivia { leaves.append(leaf) }
        }
        guard let first = leaves.first, first.kind == .command, first.range.contains(offset),
              graphicCommand(first) == .start else { return nil }
        var end = first.range.upperBound
        var i = 1
        while i < leaves.count, [.string, .number, .hash, .schemeText].contains(leaves[i].kind) {
            end = leaves[i].range.upperBound
            i += 1
        }
        // The stop in the same voice: up to the end of the block holding it.
        let limit = LensBlockFinder.block(in: tree, at: first.range.lowerBound)?.range.upperBound ?? tree.bytes.count
        var depth = 0
        var stop: Range<Int>?
        for leaf in leaves[i...] where leaf.range.upperBound <= limit && leaf.kind == .command {
            switch graphicCommand(leaf) {
            case .start?: depth += 1
            case .stop?:
                if depth == 0 { stop = leaf.range }
                depth -= 1
            case nil: break
            }
            if stop != nil { break }
        }
        return GraphicSpan(start: first.range.lowerBound..<end, stop: stop)
    }

    /// Removes the graphic at `offset`: its start (with its arguments) and
    /// its stop. Nothing else moves; the note it started on is selected.
    public func removeGraphic(at offset: Int) -> ScoreEdit? {
        guard let span = graphic(at: offset) else { return nil }
        var edits = [lineAwareRemoval(span.start)]
        if let stop = span.stop { edits.append(lineAwareRemoval(stop)) }
        guard edits.isNonOverlapping else { return nil }
        let owner = events.lastIndex { $0.range.lowerBound <= span.start.lowerBound }
            ?? events.firstIndex { $0.range.lowerBound >= span.start.upperBound }
        return ScoreEdit(name: "Delete Graphic", edits: edits,
                         selectionAnchors: owner.map { [edits.mapOffset(events[$0].range.lowerBound)] } ?? [])
    }

    enum GraphicEnd { case start, stop }

    func graphicCommand(_ leaf: SyntaxNode) -> GraphicEnd? {
        let text = tree.string(leaf.range)
        for (prefix, end) in [("\\start", GraphicEnd.start), ("\\stop", .stop)] where text.hasPrefix(prefix) {
            let rest = text.dropFirst(prefix.count)
            guard let initial = rest.first, initial.isUppercase, !Self.builtinSpans.contains(String(rest)) else { return nil }
            return end
        }
        return nil
    }

    /// The removal of a command: alone on its line, the whole line goes;
    /// otherwise as a mark goes, with one of its spaces.
    func lineAwareRemoval(_ r: Range<Int>) -> TextEdit {
        let b = tree.bytes
        var s = r.lowerBound
        while s > 0, b[s - 1] == 0x20 || b[s - 1] == 0x09 { s -= 1 }
        var e = r.upperBound
        while e < b.count, b[e] == 0x20 || b[e] == 0x09 { e += 1 }
        if s > 0, b[s - 1] == 0x0A, e < b.count, b[e] == 0x0A { return TextEdit(s..<(e + 1), "") }
        return markRemoval(r)
    }
}

/// A tempo mark (`\tempo "Allegro" 4 = 120`) as something the score can
/// select: LilyPond links the printed mark to its `\tempo`, so a click
/// finds it, ⌫ deletes it, ⌥H hides it (the tempo still plays), and copy,
/// cut and paste move it.
extension ScoreEditor {
    static let hiddenTempo = "\\once \\omit Score.MetronomeMark"

    /// The whole `\tempo …` command whose `\tempo` holds `offset`: its text
    /// (a string or one `\markup` argument), then the metronome mark.
    public func tempoMark(at offset: Int) -> Range<Int>? {
        var leaves: [SyntaxNode] = []
        tree.root.forEachLeaf { leaf in
            if leaf.range.upperBound > offset, !leaf.kind.isTrivia { leaves.append(leaf) }
        }
        guard let first = leaves.first, first.kind == .command, first.range.contains(offset),
              tree.string(first.range) == "\\tempo" else { return nil }
        var end = first.range.upperBound
        var i = 1
        // The text: a string, or `\markup` with commands up to its first
        // whole argument (a string, word or brace group).
        if i < leaves.count, leaves[i].kind == .string {
            end = leaves[i].range.upperBound
            i += 1
        } else if i < leaves.count, tree.string(leaves[i].range) == "\\markup" {
            var depth = 0
            i += 1
            while i < leaves.count {
                let leaf = leaves[i]
                end = leaf.range.upperBound
                i += 1
                if leaf.kind == .openBrace { depth += 1; continue }
                if leaf.kind == .closeBrace { depth -= 1; if depth <= 0 { break }; continue }
                if depth == 0, leaf.kind == .string || leaf.kind == .word { break }
                if depth == 0, leaf.kind != .command, leaf.kind != .number, leaf.kind != .scheme { break }
            }
        }
        // The mark: `4. = 60`, `4 = 60-72`.
        let mark = leaves[i...].prefix { [.number, .dot, .equals, .direction].contains($0.kind) }
        if mark.contains(where: { $0.kind == .equals }), let last = mark.last { end = last.range.upperBound }
        return end > first.range.upperBound ? first.range.lowerBound..<end : nil
    }

    /// `\once \omit Score.MetronomeMark` and the space after it, just before `offset`.
    private func tempoHider(before offset: Int) -> Range<Int>? {
        let t = Array((Self.hiddenTempo + " ").utf8)
        let lower = offset - t.count
        guard lower >= 0, Array(tree.bytes[lower..<offset]) == t else { return nil }
        return lower..<offset
    }

    /// Whether the tempo mark at `range` is hidden from the page.
    public func isTempoHidden(_ range: Range<Int>) -> Bool { tempoHider(before: range.lowerBound) != nil }

    public func removeTempo(at offset: Int) -> ScoreEdit? {
        guard let r = tempoMark(at: offset) else { return nil }
        let whole = tempoHider(before: r.lowerBound).map { $0.lowerBound..<r.upperBound } ?? r
        let edit = markRemoval(whole)
        let anchors = tree.events.firstIndex { $0.range.lowerBound >= r.upperBound }.map { [edit].mapOffset(tree.events[$0].range.lowerBound) }
        return ScoreEdit(name: "Delete Tempo", edits: [edit], selectionAnchors: anchors.map { [$0] } ?? [])
    }

    /// Hides the printed mark, keeping its tempo for playback and the MIDI;
    /// again shows it. The selection stays on the mark.
    public func toggleTempoHidden(at offset: Int) -> (edit: ScoreEdit, selection: Range<Int>)? {
        guard let r = tempoMark(at: offset) else { return nil }
        if let hider = tempoHider(before: r.lowerBound) {
            let edit = TextEdit(hider, "")
            return (ScoreEdit(name: "Show Tempo", edits: [edit], selectionAnchors: []), (r.lowerBound - hider.count)..<(r.upperBound - hider.count))
        }
        let text = Self.hiddenTempo + " "
        let edit = TextEdit.insert(text, at: r.lowerBound)
        return (ScoreEdit(name: "Hide Tempo", edits: [edit], selectionAnchors: []), (r.lowerBound + text.utf8.count)..<(r.upperBound + text.utf8.count))
    }

    /// The tempo command `text` is, alone (what copying a tempo mark puts
    /// on the clipboard), or nil.
    public static func tempoCommand(in text: String) -> String? {
        let trimmed = text.split(whereSeparator: { $0 == "\n" || $0 == "\t" }).joined(separator: " ")
            .drop { $0 == " " }
        var s = String(trimmed)
        while s.last == " " { s.removeLast() }
        let tree = SyntaxTree(s)
        guard s.hasPrefix("\\tempo"), tree.events.isEmpty, let r = ScoreEditor(tree).tempoMark(at: 0),
              r == 0..<s.utf8.count else { return nil }
        return s
    }
}

/// `,`: a breath mark (`\breathe`) after an event, or none.
extension ScoreEditor {
    public func toggleBreath(after eventIndex: Int) -> ScoreEdit? {
        guard tree.events.indices.contains(eventIndex) else { return nil }
        let end = tree.events[eventIndex].range.upperBound
        let b = tree.bytes, word = Array("\\breathe".utf8)
        var i = end
        while i < b.count, [0x20, 0x09, 0x0A].contains(b[i]) { i += 1 }
        let anchor = [tree.events[eventIndex].range.lowerBound]
        if i + word.count <= b.count, Array(b[i..<(i + word.count)]) == word, !isWordByte(at: i + word.count) {
            return ScoreEdit(name: "Remove Breath Mark", edits: [TextEdit(end..<(i + word.count), "")], selectionAnchors: anchor)
        }
        return ScoreEdit(name: "Add Breath Mark", edits: [.insert(" \\breathe", at: end)], selectionAnchors: anchor)
    }
}

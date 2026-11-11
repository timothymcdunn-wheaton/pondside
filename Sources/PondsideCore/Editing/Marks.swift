/// Marks typed with one key in the score, each a small family whose key
/// cycles through its variants and then off: `u` fermata → short → square
/// → very long → none. Pressing the key again is how its variants are found;
/// the status line names the next one (DESIGN.md §16).
public struct NotationMark: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// Post-events on each selected note or rest (`-.`, `\fermata`).
        case postEvent
        /// A caesura (`\caesura`) after the last selected event.
        case caesura
        /// A single-note tremolo (`c4:32`) on each selected note; variants
        /// are stroke counts.
        case tremolo
    }

    public struct Variant: Hashable, Sendable {
        public var name: String
        /// The LilyPond text written (for a tremolo, its number of strokes).
        public var text: String
        public init(_ name: String, _ text: String) { self.name = name; self.text = text }
    }

    /// The command this mark is (`add.staccato`).
    public var command: CommandID
    public var key: Character
    public var kind: Kind
    public var variants: [Variant]
    /// Rests take it too (fermatas, caesuras).
    public var onRests: Bool

    public init(_ command: CommandID, key: Character, kind: Kind = .postEvent, onRests: Bool = false, _ variants: [Variant]) {
        self.command = command
        self.key = key
        self.kind = kind
        self.variants = variants
        self.onRests = onRests
    }

    /// The key as shown in hints: `"` reads as ⇧' on the keycap.
    public var keyLabel: String { String(key) }
}

public enum NotationMarks {
    public static let all: [NotationMark] = [
        NotationMark("add.staccato", key: "'", [.init("Staccato", "-."), .init("Staccatissimo", "-!")]),
        NotationMark("add.tenuto", key: "\"", [.init("Tenuto", "--"), .init("Portato", "-_")]),
        NotationMark("add.accent", key: "v", [.init("Accent", "->"), .init("Marcato", "-^")]),
        NotationMark("add.fermata", key: "u", onRests: true, [
            .init("Fermata", "\\fermata"), .init("Short fermata", "\\shortfermata"),
            .init("Square fermata", "\\longfermata"), .init("Very long fermata", "\\verylongfermata"),
        ]),
        NotationMark("add.caesura", key: "/", kind: .caesura, onRests: true, [.init("Caesura", "\\caesura")]),
        NotationMark("add.harmonic", key: "o", [.init("Harmonic", "\\flageolet"), .init("Open", "\\open")]),
        NotationMark("add.stopped", key: "+", [.init("Stopped", "-+"), .init("Snap pizzicato", "\\snappizzicato")]),
        NotationMark("add.bowing", key: "n", [.init("Down-bow", "\\downbow"), .init("Up-bow", "\\upbow")]),
        NotationMark("add.ornament", key: "w", [
            .init("Trill", "\\trill"), .init("Mordent", "\\mordent"), .init("Pralltriller", "\\prall"), .init("Turn", "\\turn"),
        ]),
        NotationMark("add.tremolo", key: "z", kind: .tremolo, [
            .init("Tremolo, 3 strokes", "3"), .init("Tremolo, 2 strokes", "2"), .init("Tremolo, 1 stroke", "1"),
        ]),
        NotationMark("add.laissezVibrer", key: "l", [.init("Let ring (l.v.)", "\\laissezVibrer")]),
        NotationMark("add.glissando", key: "G", [.init("Glissando", "\\glissando")]),
        NotationMark("add.arpeggio", key: "W", [.init("Arpeggio", "\\arpeggio")]),
    ]

    public static func mark(forKey c: Character) -> NotationMark? { all.first { $0.key == c } }
    public static func mark(_ command: CommandID) -> NotationMark? { all.first { $0.command == command } }
}

extension ScoreEditor {
    /// What a mark key did: the edit, and the variant now on the music
    /// (nil: the mark was removed).
    public struct MarkResult: Sendable {
        public var edit: ScoreEdit
        public var variant: Int?
    }

    /// Steps `mark` on to its next variant on the selection: the first
    /// event's state decides, and every event gets the same one.
    public func cycle(_ mark: NotationMark, events eventIndices: [Int]) -> MarkResult? {
        let sorted = Array(Set(eventIndices)).sorted()
        let eligible = sorted.filter { tree.events[$0].isPitched || (mark.onRests && tree.events[$0].acceptsNoteEntry) }
        guard let first = eligible.first else { return nil }
        switch mark.kind {
        case .postEvent:
            let texts = mark.variants.map(\.text)
            func present(_ e: Int) -> [Range<Int>] {
                tree.events[e].postEvents.filter { r in texts.contains(Self.core(ofText: tree.string(r))) || texts.contains(tree.string(r)) }
            }
            let current = present(first).first.flatMap { r in
                texts.firstIndex(of: tree.string(r)) ?? texts.firstIndex(of: Self.core(ofText: tree.string(r)))
            }
            let next = current.map { $0 + 1 < texts.count ? $0 + 1 : nil } ?? 0
            var edits: [TextEdit] = []
            for e in eligible {
                for r in present(e) {
                    let joins = isWordByte(at: r.lowerBound - 1) && isWordByte(at: r.upperBound)
                    edits.append(TextEdit(r, joins ? " " : ""))
                }
                if let next {
                    let text = texts[next]
                    let at = tree.events[e].range.upperBound
                    let separate = isWordByte(text.utf8.last) && isWordByte(at: at)
                    edits.append(.insert(separate ? text + " " : text, at: at))
                }
            }
            guard !edits.isEmpty else { return nil }
            let name = next.map { mark.variants[$0].name } ?? "Remove \(mark.variants[current ?? 0].name)"
            return MarkResult(edit: ScoreEdit(name: name, edits: edits, selectionAnchors: anchorsAfter(edits, events: sorted)), variant: next)
        case .caesura:
            guard let last = eligible.last, let edit = toggleCaesura(after: last) else { return nil }
            return MarkResult(edit: edit, variant: edit.name.hasPrefix("Remove") ? nil : 0)
        case .tremolo:
            return cycleTremolo(mark, events: eligible.filter { tree.events[$0].isPitched })
        }
    }

    /// `\caesura` after an event, or none: LilyPond's railroad tracks.
    public func toggleCaesura(after eventIndex: Int) -> ScoreEdit? {
        guard tree.events.indices.contains(eventIndex) else { return nil }
        let end = tree.events[eventIndex].range.upperBound
        let anchor = [tree.events[eventIndex].range.lowerBound]
        let word = Array("\\caesura".utf8)
        var i = end
        let b = tree.bytes
        while i < b.count, [0x20, 0x09, 0x0A].contains(b[i]) { i += 1 }
        if i + word.count <= b.count, Array(b[i..<(i + word.count)]) == word, !isWordByte(at: i + word.count) {
            return ScoreEdit(name: "Remove Caesura", edits: [TextEdit(end..<(i + word.count), "")], selectionAnchors: anchor)
        }
        return ScoreEdit(name: "Caesura", edits: [.insert(" \\caesura", at: end)], selectionAnchors: anchor)
    }

    /// The text that marks a sync line: a dotted bar line through every
    /// staff at that moment, which takes no time and leaves the bar count
    /// alone.
    public static let syncLine = "\\bar \";\" "

    /// A sync line before the first selected event, or none.
    public func toggleSyncLine(before eventIndex: Int) -> ScoreEdit? {
        guard tree.events.indices.contains(eventIndex) else { return nil }
        let start = tree.events[eventIndex].range.lowerBound
        let anchor = [start]
        let b = tree.bytes
        var j = start
        while j > 0, [0x20, 0x09, 0x0A].contains(b[j - 1]) { j -= 1 }
        let mark = Array("\\bar \";\"".utf8)
        if j >= mark.count, Array(b[(j - mark.count)..<j]) == mark {
            return ScoreEdit(name: "Remove Sync Line", edits: [TextEdit((j - mark.count)..<start, "")], selectionAnchors: anchor)
        }
        return ScoreEdit(name: "Sync Line", edits: [.insert(Self.syncLine, at: start)],
                         selectionAnchors: [start + Self.syncLine.utf8.count])
    }

    /// `:N` straight after a note's duration; strokes cycle 3 → 2 → 1 → none.
    func cycleTremolo(_ mark: NotationMark, events eligible: [Int]) -> MarkResult? {
        guard let first = eligible.first else { return nil }
        let b = tree.bytes
        func tremolo(_ e: Int) -> (range: Range<Int>, value: Int)? {
            let at = tree.events[e].duration?.upperBound ?? tree.events[e].durationInsertion
            guard at < b.count, b[at] == UInt8(ascii: ":") else { return nil }
            var j = at + 1
            while j < b.count, (0x30...0x39).contains(b[j]) { j += 1 }
            return (at..<j, Int(String(decoding: b[(at + 1)..<j], as: UTF8.self)) ?? 0)
        }
        func flags(_ e: Int) -> Int { max(0, tree.events[e].effectiveDuration.log - 2) }
        func strokes(_ e: Int) -> Int? {
            guard let t = tremolo(e), t.value >= 8 else { return nil }
            var v = t.value, n = 0
            while v > 1 { v /= 2; n += 1 }
            return max(1, n - 2 - flags(e))
        }
        let order = mark.variants.compactMap { Int($0.text) }
        let current = strokes(first).flatMap { order.firstIndex(of: $0) }
        let next = current.map { $0 + 1 < order.count ? $0 + 1 : nil } ?? (tremolo(first) == nil ? 0 : nil)
        var edits: [TextEdit] = []
        for e in eligible {
            let value = next.map { 1 << (2 + order[$0] + flags(e)) }
            if let t = tremolo(e) {
                edits.append(TextEdit(t.range, value.map { ":\($0)" } ?? ""))
            } else if let value {
                edits.append(.insert(":\(value)", at: tree.events[e].duration?.upperBound ?? tree.events[e].durationInsertion))
            }
        }
        guard !edits.isEmpty else { return nil }
        let name = next.map { mark.variants[$0].name } ?? "Remove Tremolo"
        return MarkResult(edit: ScoreEdit(name: name, edits: edits, selectionAnchors: anchorsAfter(edits, events: eligible)), variant: next)
    }
}

/// How a mark looks before LilyPond engraves it: a SMuFL glyph (Bravura,
/// as the lens draws) or a few words, and where it sits on the note.
public struct MarkGhost: Hashable, Sendable {
    public enum Placement: Hashable, Sendable {
        /// Above the note, clear of the staff and the notehead.
        case above
        /// On the stem, above the notehead (tremolo strokes).
        case stem
        /// After the note, at the top of the staff (caesura, breath mark).
        case after
    }
    /// SMuFL character, or nil to draw `text`.
    public var glyph: Character?
    public var text: String
    public var placement: Placement

    public init(glyph: Character?, text: String, placement: Placement = .above) {
        self.glyph = glyph
        self.text = text
        self.placement = placement
    }
}

extension NotationMark {
    /// The ghost of variant `index`.
    public func ghost(_ index: Int) -> MarkGhost? {
        guard variants.indices.contains(index) else { return nil }
        let v = variants[index]
        switch kind {
        case .tremolo:
            let strokes: [String: Character] = ["1": "\u{E220}", "2": "\u{E221}", "3": "\u{E222}"]
            return MarkGhost(glyph: strokes[v.text], text: v.name, placement: .stem)
        case .caesura:
            return MarkGhost(glyph: "\u{E4D1}", text: "//", placement: .after)
        case .postEvent:
            if let g = Self.smufl[v.text] { return MarkGhost(glyph: g, text: v.name) }
            return MarkGhost(glyph: nil, text: Self.words[v.text] ?? v.name.lowercased())
        }
    }

    static let smufl: [String: Character] = [
        "-.": "\u{E4A2}", "-!": "\u{E4A8}", "--": "\u{E4A4}", "-_": "\u{E4B2}", "->": "\u{E4A0}", "-^": "\u{E4AC}",
        "\\fermata": "\u{E4C0}", "\\shortfermata": "\u{E4C4}", "\\longfermata": "\u{E4C6}", "\\verylongfermata": "\u{E4C8}",
        "\\flageolet": "\u{E614}", "\\open": "\u{E5E7}", "-+": "\u{E5E5}", "\\snappizzicato": "\u{E631}",
        "\\downbow": "\u{E610}", "\\upbow": "\u{E612}",
        "\\trill": "\u{E566}", "\\mordent": "\u{E56D}", "\\prall": "\u{E56C}", "\\turn": "\u{E567}",
    ]
    static let words: [String: String] = ["\\laissezVibrer": "l.v.", "\\glissando": "gliss.", "\\arpeggio": "arp."]

    /// The breath mark's ghost (`,`).
    public static let breathGhost = MarkGhost(glyph: "\u{E4CE}", text: ",", placement: .after)
}

extension MarkGhost {
    /// The ghost of a post-event typed as LilyPond (`-.`, `^\fermata`, `\trill`).
    public static func forPostEvent(_ text: String) -> MarkGhost? {
        var t = Substring(text)
        if t.count > 1, let f = t.first, "^_".contains(f) { t = "-" + t.dropFirst() }
        if t.hasPrefix("-\\") { t = t.dropFirst() }
        let key = String(t)
        if let g = NotationMark.smufl[key] { return MarkGhost(glyph: g, text: key) }
        if let w = NotationMark.words[key] { return MarkGhost(glyph: nil, text: w) }
        return nil
    }
}

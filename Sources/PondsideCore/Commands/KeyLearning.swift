/// Which keys the user already knows, learnt from what they do: a command
/// run three times by its key is known, and drops out of the hint bar so the
/// bar teaches the next thing instead. A command run some other way (menu,
/// palette, a chord) earns a tip naming its key, a few times at most.
///
/// Kept in the app's preferences as text (`serialized`): one command per
/// line, `id byKey otherwise tips`.
public struct KeyLearning: Hashable, Sendable {
    public struct Record: Hashable, Sendable {
        public var byKey = 0
        public var otherwise = 0
        public var tips = 0
    }

    public private(set) var records: [CommandID: Record] = [:]

    /// Uses by key after which a command counts as known.
    public static let learnedAfter = 3
    /// Tips per command, ever.
    public static let maxTips = 3

    public init() {}

    public init(serialized text: String) {
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ")
            guard f.count == 4, let k = Int(f[1]), let o = Int(f[2]), let t = Int(f[3]) else { continue }
            records[CommandID(rawValue: String(f[0]))] = Record(byKey: k, otherwise: o, tips: t)
        }
    }

    public var serialized: String {
        records.keys.sorted().map { id in
            let r = records[id]!
            return "\(id.rawValue) \(r.byKey) \(r.otherwise) \(r.tips)"
        }.joined(separator: "\n")
    }

    public func isLearned(_ id: CommandID) -> Bool { (records[id]?.byKey ?? 0) >= Self.learnedAfter }

    public mutating func noteUsed(_ id: CommandID, byKey: Bool) {
        if byKey { records[id, default: Record()].byKey += 1 } else { records[id, default: Record()].otherwise += 1 }
    }

    /// After `spec` ran some other way than its key: the tip to show
    /// ("Next time: ⇧C"), or nil when the key is known, the command has no
    /// key quicker than the way it was run, or enough tips were shown.
    public mutating func tip(after spec: CommandSpec) -> String? {
        guard !isLearned(spec.id), records[spec.id, default: Record()].tips < Self.maxTips else { return nil }
        let key: String
        if let s = spec.shortcut { key = s.description }
        else if let k = spec.keys.first { key = k }
        else { return nil }
        records[spec.id, default: Record()].tips += 1
        return "\(spec.title): next time press \(key)"
    }
}

/// One entry of the hint bar: keys, then what they do.
public struct Hint: Hashable, Sendable {
    public var keys: String
    public var label: String
    /// The command it teaches; nil for a gesture ("click a note").
    public var command: CommandID?
    public init(_ keys: String, _ label: String, _ command: CommandID? = nil) {
        self.keys = keys
        self.label = label
        self.command = command
    }
    public var text: String { keys + " " + label }
}

/// The hint bar's contents for what is selected in the score: only what
/// applies here, the keys the user hasn't learnt first, so the bar keeps
/// teaching and stops repeating what is known.
public enum ScoreHints {
    public enum Selection: Hashable, Sendable {
        /// Nothing: a click is the way in.
        case none
        /// A clicked insertion point, or entering notes after the selection.
        case entering
        case note
        case rest
        /// Two or more events.
        case notes
        case collection
        case cue
        /// A slur, hairpin, articulation, dynamic, tempo or time signature.
        case mark
    }

    /// What the selection's keys are, in the order they matter most.
    public static func candidates(_ s: Selection) -> [Hint] {
        switch s {
        case .none:
            return [Hint("click", "a note or empty staff"), Hint("←→", "walk the score", "go.next"),
                    Hint("⌥drag", "marks a graphics range")]
        case .entering:
            return [Hint("a–g", "note", "add.note"), Hint("r", "rest", "add.rest"), Hint("1 2 4 8", "duration", "edit.duration"),
                    Hint(".", "dot", "edit.dot"), Hint("= - 0", "♯ ♭ ♮", "add.armAccidental"), Hint("⎋", "done", "edit.disarm")]
        case .note:
            return [Hint("a–g", "add after", "add.note"), Hint("↑↓", "pitch", "edit.up"), Hint("1 2 4 8", "duration", "edit.duration"),
                    Hint("'", "staccato", "add.staccato"), Hint("v", "accent", "add.accent"), Hint("\\", "dynamic", "add.dynamic"),
                    Hint("u", "fermata", "add.fermata"), Hint("/", "caesura", "add.caesura"), Hint("\"", "tenuto", "add.tenuto"),
                    Hint("o", "harmonic", "add.harmonic"), Hint("n", "bowing", "add.bowing"), Hint("w", "trill", "add.ornament"),
                    Hint("z", "tremolo", "add.tremolo"), Hint("x", "notehead", "add.notehead"), Hint("⇧G", "glissando", "add.glissando"), Hint("⇧S", "sync line", "add.syncLine")]
        case .rest:
            return [Hint("a–g", "add after", "add.note"), Hint("1 2 4 8", "duration", "edit.duration"), Hint("u", "fermata", "add.fermata"),
                    Hint("/", "caesura", "add.caesura"), Hint("⌫", "delete", "edit.delete")]
        case .notes:
            return [Hint("s", "slur", "add.slur"), Hint("< >", "hairpin", "add.crescendo"), Hint("t", "tuplet", "add.tuplet"),
                    Hint("'", "staccato", "add.staccato"), Hint("r", "repeat", "add.repeat"), Hint("[ ]", "beam", "add.beam"),
                    Hint("⇧B", "box", "add.box"), Hint("⇧A", "arrow", "add.arrow"), Hint("⇧F", "time field", "add.timeField"),
                    Hint("i", "invert", "edit.invert")]
        case .collection:
            return [Hint("a–g", "add a pitch", "add.note"), Hint("⌥←→", "move", "edit.collectionLater"),
                    Hint("⌥⇧↑↓", "staff", "edit.collectionStaffUp"), Hint("r", "repeat", "add.repeat"), Hint("i", "invert", "edit.invert")]
        case .cue:
            return [Hint("⌫", "delete the cue", "edit.delete"), Hint("←→", "walk the score", "go.next")]
        case .mark:
            return [Hint("⌫", "delete it", "edit.delete"), Hint("←→", "walk the score", "go.next")]
        }
    }

    /// Up to `limit` hints: unlearnt first in their own order, then the
    /// learnt ones only if there is room left.
    public static func hints(for s: Selection, learning: KeyLearning, limit: Int = 4) -> [Hint] {
        let all = candidates(s)
        let fresh = all.filter { $0.command.map { !learning.isLearned($0) } ?? true }
        let known = all.filter { $0.command.map(learning.isLearned) ?? false }
        return Array((fresh + known).prefix(limit))
    }

    /// The ⇧ layer, shown while ⇧ is held alone in the score.
    public static func shiftLayer(_ keymap: Keymap) -> [Hint] {
        ScoreKeys.shiftLayer.compactMap { c in
            let id = ScoreKeys.commands[c] ?? NotationMarks.mark(forKey: c)?.command
            guard let id, let spec = keymap.commands[id] else { return nil }
            return Hint(ScoreKeys.label(c), shortNames[id] ?? spec.shortTitle, id)
        }
    }

    static let shortNames: [CommandID: String] = [
        "add.time": "meter", "add.key": "key", "add.dynamic": "dynamics", "add.box": "box",
        "add.bar": "add bar", "edit.source": "edit source", "edit.hide": "hide",
    ]
}

extension CommandSpec {
    /// The title without its verb or ellipsis, for hints: "Add Clef…" → "clef".
    public var shortTitle: String {
        var t = title
        for prefix in ["Add ", "Insert ", "Toggle ", "Edit "] where t.hasPrefix(prefix) { t.removeFirst(prefix.count) }
        while t.hasSuffix("…") { t.removeLast() }
        return t.lowercased()
    }
}

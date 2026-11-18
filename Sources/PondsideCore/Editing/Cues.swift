/// Electronics cues: `\ecue "12"` (lilypond-electronics-staff), written in a
/// voice of skips at their exact moments, `s4*0\ecue "12"`.
///
/// `q` puts the next cue at the selection's start on the voice the score
/// keeps its cues in (`CueStaves.cueVoice`), like `k` does a collection. A
/// click on a cue's box selects its `\ecue "12"`; ⌫ deletes it, and the
/// zero-length skip that carried it when nothing else rides on that skip.
public struct ScoreCue: Sendable, Hashable {
    /// `\ecue` through its label string.
    public var command: Range<Int>
    /// The label, unquoted ("12").
    public var label: String
    /// What deleting the cue removes: the command, and the `s4*0` carrying
    /// it when the cue is all that skip carries, with one run of spaces.
    public var removal: Range<Int>
}

extension SyntaxTree {
    /// Every `\ecue "…"` (and `\ecueToCaesura "…"`) in the file, in source order.
    public var cues: [ScoreCue] {
        var leaves: [SyntaxNode] = []
        root.forEachLeaf { if !$0.kind.isTrivia { leaves.append($0) } }
        var found: [ScoreCue] = []
        for i in leaves.indices where leaves[i].kind == .command && CueStaves.commands.contains(string(leaves[i].range)) {
            guard i + 1 < leaves.count, leaves[i + 1].kind == .string else { continue }
            let command = leaves[i].range.lowerBound..<leaves[i + 1].range.upperBound
            let label = String(string(leaves[i + 1].range).dropFirst().dropLast())
            found.append(ScoreCue(command: command, label: label, removal: cueRemoval(command, next: leaves[safe: i + 2])))
        }
        return found
    }

    /// The cue whose source contains `offset`.
    public func cue(at offset: Int) -> ScoreCue? {
        cues.first { $0.command.contains(offset) }
    }

    private func cueRemoval(_ command: Range<Int>, next: SyntaxNode?) -> Range<Int> {
        let b = bytes
        func isSpace(_ i: Int) -> Bool { b.indices.contains(i) && (b[i] == 0x20 || b[i] == 0x09) }
        var start = command.lowerBound
        // The skip right before it, `s4*0`, goes too unless something else
        // rides on it after the cue (`\edesc "…"`, a dynamic, a tweak).
        if let carrier = events.last(where: { $0.range.upperBound <= command.lowerBound }),
           carrier.kind == .spacer, carrier.duration.map({ string($0).hasSuffix("*0") }) == true,
           b[carrier.range.upperBound..<command.lowerBound].allSatisfy({ $0 == 0x20 || $0 == 0x09 }),
           carrier.postEvents.allSatisfy({ $0.upperBound <= command.lowerBound }),
           !(next.map { n in
               n.range.lowerBound >= command.upperBound
                   && b[command.upperBound..<n.range.lowerBound].allSatisfy({ $0 == 0x20 || $0 == 0x09 })
                   && (n.kind == .command || n.kind == .direction) && !CueStaves.commands.contains(string(n.range))
                   && events.allSatisfy { $0.range.lowerBound != n.range.lowerBound }
           } ?? false) {
            start = carrier.range.lowerBound
        }
        var lower = start, upper = command.upperBound
        while isSpace(lower - 1) { lower -= 1 }
        if lower < start { return lower..<upper }
        // Nothing before it to join: keep the space after (`c'4\ecue "3" d'`).
        guard start == 0 || b[start - 1] == 0x0A || b[start - 1] == 0x7B else { return start..<upper }
        while isSpace(upper) { upper += 1 }
        return start..<upper
    }
}

extension ScoreEditor {
    /// Deletes a cue (and its empty carrier skip); every other note keeps its pitch.
    public func deleteCue(_ cue: ScoreCue, parse: ((String) -> SyntaxTree)? = nil) -> ScoreEdit? {
        deleteCues([cue], parse: parse)
    }

    /// Deletes a discontiguous set of cues in one edit, preserving all other music.
    public func deleteCues(_ cues: [ScoreCue], parse: ((String) -> SyntaxTree)? = nil) -> ScoreEdit? {
        guard let cue = cues.min(by: { $0.command.lowerBound < $1.command.lowerBound }) else { return nil }
        let removed = SourceSelection(ranges: cues.map(\.removal)).ranges
        let parse = parse ?? { SyntaxTree($0, language: tree.events.first?.language ?? .nederlands) }
        guard var edit = finishingCollectionEdit(removed.map { TextEdit($0, "") }, removed: removed, carrier: nil,
                                                 pitches: [], name: cues.count == 1 ? "Delete Cue \(cue.label)" : "Delete Cues", parse: parse) else { return nil }
        // The music before it (else after it) in its voice stays selected.
        let voice = CollectionTimeline.topLevelValue(containing: cue.command.lowerBound, in: tree)
        func inVoice(_ e: Int) -> Bool {
            !removed.contains(where: { $0.contains(tree.events[e].range.lowerBound) }) && tree.events[e].kind != .lyric
                && voice.map { $0.contains(tree.events[e].range.lowerBound) } ?? true
        }
        let neighbour = tree.events.indices.last { inVoice($0) && tree.events[$0].range.upperBound <= cue.removal.lowerBound }
            ?? tree.events.indices.first { inVoice($0) && tree.events[$0].range.lowerBound >= cue.removal.upperBound }
        if let neighbour { edit.selectionAnchors = [edit.edits.mapOffset(tree.events[neighbour].range.lowerBound)] }
        return edit
    }
}

public enum CueStaves {
    static let commands: Set<String> = ["\\ecue", "\\ecueToCaesura"]

    /// The label after the highest numbered cue in the score's files.
    public static func nextLabel(trees: [SyntaxTree]) -> String {
        String((trees.flatMap(\.cues).compactMap { Int($0.label) }.max() ?? 0) + 1)
    }

    /// Whether the score can engrave a cue: one of its files defines `\ecue`.
    public static func defined(texts: [String]) -> Bool {
        texts.contains { $0.contains("ecue =") || $0.contains("ecue=") }
    }

    /// The voice the score keeps its cues in: the music variable holding the
    /// most; else one named for them (`electronicsCues`); else the staff
    /// the score keeps its collections on. Nil: none.
    public static func cueVoice(trees: [SyntaxTree], preferredName: String? = nil) -> CollectionStaves.Voice? {
        let staves = CollectionStaves.voices(trees: trees)
        var best: (voice: CollectionStaves.Voice, count: Int)?
        var named: CollectionStaves.Voice?
        var preferred: CollectionStaves.Voice?
        for (f, tree) in trees.enumerated() {
            let cues = tree.cues
            let children = tree.root.children
            for (i, node) in children.enumerated() where node.kind == .assignment {
                guard let name = node.children.first,
                      let value = children[(i + 1)...].first(where: { !$0.kind.isTrivia }),
                      value.kind == .sequential,
                      tree.events.contains(where: { value.range.contains($0.range.lowerBound) && $0.kind != .lyric })
                else { continue }
                let key = tree.string(name.range)
                let staff = staves.first { $0.name == key }
                let voice = CollectionStaves.Voice(staff: staff?.staff ?? -1, file: f, name: key, value: value.range,
                                                   staffFile: staff?.staffFile ?? f, declaration: staff?.declaration ?? value.range)
                if key == preferredName { preferred = voice }
                let count = cues.filter { value.range.contains($0.command.lowerBound) }.count
                if count > (best?.count ?? 0) { best = (voice, count) }
                if named == nil, key.lowercased().hasSuffix("cues") { named = voice }
            }
        }
        return preferred ?? best?.voice ?? named ?? CollectionStaves.collectionStaff(trees: trees)
    }

    public struct Placement: Sendable {
        /// Edits by file index, each against that file's current text.
        public var edits: [Int: [TextEdit]]
        /// The file the cue is in, and its label.
        public var file: Int
        public var label: String
        /// The moment fell inside a note there: the cue went where it ends.
        public var snapped: Bool
        public var voiceName: String
        /// A cue already stands at this moment in the voice: no edits, this is it.
        public var existing: ScoreCue?
        /// Cues renumbered to make room (old label → new), their labels
        /// rewritten in `edits`: a cue added before numbered cues takes the
        /// number of the first one after it, and they move up by one.
        public var renames: [String: String] = [:]
    }

    /// The label for a new cue at `here` and the renumbering that makes
    /// room for it. After every numbered cue (or none): the next number,
    /// nothing renamed. Before some: the number of the first cue after it,
    /// and every cue numbered from there moves up by one, so the numbers
    /// stay in score order. Numbers already out of score order around
    /// `here`, or a cue whose moment can't be found: the next number.
    public static func label(at here: LensFraction, trees: [SyntaxTree]) -> (label: String, renames: [String: String]) {
        let fallback = (nextLabel(trees: trees), [String: String]())
        var numbered: [(number: Int, moment: LensFraction)] = []
        for tree in trees {
            var timelines: [Range<Int>: CollectionTimeline] = [:]
            for cue in tree.cues {
                guard let number = Int(cue.label), String(number) == cue.label, number > 0 else { continue }
                guard let value = CollectionTimeline.topLevelValue(containing: cue.command.lowerBound, in: tree) else { return fallback }
                if timelines[value] == nil {
                    timelines[value] = CollectionTimeline(tree: tree, root: trees.first, at: cue.command.lowerBound)
                }
                guard let moment = timelines[value]?.moment(at: cue.command.lowerBound) else { return fallback }
                numbered.append((number, moment))
            }
        }
        guard let first = numbered.filter({ $0.moment > here }).map(\.number).min(),
              !numbered.contains(where: { $0.moment <= here && $0.number >= first }) else { return fallback }
        var renames: [String: String] = [:]
        for n in Set(numbered.map(\.number)) where n >= first { renames[String(n)] = String(n + 1) }
        return (String(first), renames)
    }

    /// The edits that relabel `renames`' cues in each file.
    static func relabeling(_ renames: [String: String], trees: [SyntaxTree]) -> [Int: [TextEdit]] {
        var edits: [Int: [TextEdit]] = [:]
        guard !renames.isEmpty else { return edits }
        for (f, tree) in trees.enumerated() {
            for cue in tree.cues {
                guard let new = renames[cue.label] else { continue }
                let quoted = cue.label.utf8.count + 2
                edits[f, default: []].append(TextEdit((cue.command.upperBound - quoted)..<cue.command.upperBound, "\"\(new)\""))
            }
        }
        return edits
    }

    /// `q`: a cue at the moment `offset` has in `trees[file]`, numbered in
    /// score order (`label(at:trees:)`): the cues after it are renumbered
    /// in the same edits.
    public static func insertNext(at offset: Int, file: Int, into target: CollectionStaves.Voice, trees: [SyntaxTree],
                                  moment: LensFraction? = nil, parse: @escaping (Int, String) -> SyntaxTree) -> Placement? {
        guard trees.indices.contains(file), trees.indices.contains(target.file) else { return nil }
        guard let here = moment ?? CollectionTimeline(tree: trees[file], root: trees.first, at: offset)?.moment(at: offset) else { return nil }
        let (label, renames) = label(at: here, trees: trees)
        guard var placed = insert(command: "\\ecue \"\(label)\"", label: label, moment: here, into: target, trees: trees, parse: parse)
        else { return nil }
        guard placed.existing == nil, !renames.isEmpty else { return placed }
        var edits = placed.edits
        for (f, relabel) in relabeling(renames, trees: trees) { edits[f, default: []] += relabel }
        // An insertion that touches a label it renames: number it last instead.
        guard edits.values.allSatisfy(\.isNonOverlapping) else {
            let next = nextLabel(trees: trees)
            return insert(command: "\\ecue \"\(next)\"", label: next, moment: here, into: target, trees: trees, parse: parse)
        }
        placed.edits = edits
        placed.renames = renames
        return placed
    }

    /// Cue `label` at the moment `offset` (the selection's start) has in
    /// `trees[file]`, in `target`'s music, as `s4*0\ecue "label"`.
    public static func insert(label: String, at offset: Int, file: Int, into target: CollectionStaves.Voice,
                              trees: [SyntaxTree], moment: LensFraction? = nil, parse: @escaping (Int, String) -> SyntaxTree) -> Placement? {
        guard trees.indices.contains(file), trees.indices.contains(target.file) else { return nil }
        guard let here = moment ?? CollectionTimeline(tree: trees[file], root: trees.first, at: offset)?.moment(at: offset) else { return nil }
        return insert(command: "\\ecue \"\(label)\"", label: label, moment: here, into: target, trees: trees, parse: parse)
    }

    static func insert(command: String, label: String, moment here: LensFraction, into target: CollectionStaves.Voice,
                       trees: [SyntaxTree], parse: @escaping (Int, String) -> SyntaxTree) -> Placement? {
        let destination = trees[target.file]
        guard let timeline = CollectionTimeline(tree: destination, root: trees.first, at: target.value.lowerBound + 1) else { return nil }
        if let same = destination.cues.first(where: { target.value.contains($0.command.lowerBound)
            && timeline.moment(at: $0.command.lowerBound) == here }) {
            return Placement(edits: [:], file: target.file, label: same.label, snapped: false, voiceName: target.name, existing: same)
        }
        guard let (spot, snapped) = timeline.spot(at: here) else { return nil }
        if let snapped, let same = destination.cues.first(where: { target.value.contains($0.command.lowerBound)
            && timeline.moment(at: $0.command.lowerBound) == snapped }) {
            return Placement(edits: [:], file: target.file, label: same.label, snapped: true, voiceName: target.name, existing: same)
        }
        let text = "s4*0" + command
        let (inserted, _, _) = timeline.insertion(of: text, at: spot, timed: true)
        guard let edit = ScoreEditor(destination).finishingCollectionEdit(inserted, removed: [], carrier: nil, pitches: [],
                                                                         name: "Add Cue \(label)",
                                                                         parse: { parse(target.file, $0) }) else { return nil }
        return Placement(edits: [target.file: edit.edits], file: target.file, label: label, snapped: snapped != nil,
                         voiceName: target.name, existing: nil)
    }
}

extension CueStaves {
    /// The identity and musical location of a cue as it appears on the page.
    /// Source ranges can move while this stays equal, e.g. edits before a cue.
    public struct Appearance: Sendable, Hashable {
        public var command: String
        public var moment: LensFraction
        public var voice: String

        /// Where the cue stands, whatever its label. Inserting or deleting a
        /// cue between numbered ones relabels every later cue but leaves it
        /// at the same moment on the same voice: its engraved box is still
        /// the cue, only its number is stale until the next engraving.
        public var place: Place { Place(moment: moment, voice: voice) }

        public struct Place: Sendable, Hashable {
            public var moment: LensFraction
            public var voice: String
        }
    }

    public static func appearances(in tree: SyntaxTree, root: SyntaxTree? = nil) -> [Range<Int>: Appearance] {
        var result: [Range<Int>: Appearance] = [:]
        var timelines: [Range<Int>: CollectionTimeline] = [:]
        for cue in tree.cues {
            guard let value = CollectionTimeline.topLevelValue(containing: cue.command.lowerBound, in: tree) else { continue }
            if timelines[value] == nil { timelines[value] = CollectionTimeline(tree: tree, root: root, at: cue.command.lowerBound) }
            guard let moment = timelines[value]?.moment(at: cue.command.lowerBound) else { continue }
            // The assignment's name, stable as byte offsets shift.
            let assignment = tree.root.children.last { $0.kind == .assignment && $0.range.upperBound <= value.lowerBound }
            let voice = assignment?.children.first.map { tree.string($0.range) } ?? ""
            result[cue.command] = Appearance(command: tree.string(cue.command), moment: moment, voice: voice)
        }
        return result
    }
}

/// A LilyPond cue fragment. Relative moments preserve the gaps between
/// discontiguous cues; only cue commands travel, never their sounding carriers.
public struct CueClipboard: Sendable {
    public struct Item: Sendable {
        public var command: String
        public var label: String
        public var moment: LensFraction
    }
    public var items: [Item]
    public var voiceName: String? = nil

    public static func copy(_ cues: [ScoreCue], in tree: SyntaxTree, root: SyntaxTree? = nil) -> CueClipboard? {
        guard !cues.isEmpty else { return nil }
        var items: [Item] = []
        var voice: Range<Int>?
        let known = Set(tree.cues)
        let appearances = CueStaves.appearances(in: tree, root: root)
        for cue in cues.sorted(by: { $0.command.lowerBound < $1.command.lowerBound }) {
            guard known.contains(cue),
                  let value = CollectionTimeline.topLevelValue(containing: cue.command.lowerBound, in: tree),
                  voice == nil || voice == value,
                  let moment = appearances[cue.command]?.moment else { return nil }
            voice = value
            items.append(Item(command: tree.string(cue.command), label: cue.label, moment: moment))
        }
        items.sort { $0.moment < $1.moment }
        let start = items[0].moment
        for i in items.indices { items[i].moment = items[i].moment - start }
        var copied = CueClipboard(items: items)
        copied.voiceName = appearances[cues[0].command]?.voice
        return copied
    }

    /// Plain LilyPond, usable in a source editor as well as on the score.
    public var text: String {
        var result = "% Pondside cues\n"
        if let voiceName, !voiceName.isEmpty { result += "% voice: " + voiceName + "\n" }
        result += "pondsideClipboardCues = { "
        var previous = LensFraction.zero
        for item in items {
            if item.moment > previous { result += "s" + CollectionTimeline.durationText(item.moment - previous) + " " }
            result += "s4*0" + item.command + " "
            previous = item.moment
        }
        return result + "}"
    }

    public static func read(_ text: String) -> CueClipboard? {
        let trimmed = String(text.drop(while: { $0.isWhitespace }).reversed().drop(while: { $0.isWhitespace }).reversed())
        let tree = SyntaxTree(trimmed)
        guard tree.issues.isEmpty else { return nil }
        // A single command copied from a LilyPond source editor also pastes.
        if tree.cues.count == 1, let cue = tree.cues.first, tree.string(cue.command) == trimmed {
            return CueClipboard(items: [Item(command: trimmed, label: cue.label, moment: .zero)])
        }
        guard var copied = copy(tree.cues, in: tree) else { return nil }
        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
        copied.voiceName = lines.count > 1 && lines[1].hasPrefix("% voice: ") ? String(lines[1].dropFirst(9)) : nil
        guard copied.text == trimmed else { return nil }
        return copied
    }
}

extension CueStaves {
    public struct Paste: Sendable {
        public var edits: [Int: [TextEdit]]
        public var labels: [String]
        public var file: Int
        public var snapped: Bool
    }

    /// Plans the entire paste before changing any file. Occupied moments
    /// refuse the paste. Labels still present in the project get fresh numeric
    /// identities; cut cues keep their labels (and thus their patch handlers).
    public static func paste(_ clip: CueClipboard, at offset: Int, file: Int, into target: CollectionStaves.Voice,
                             trees: [SyntaxTree], parse: @escaping (Int, String) -> SyntaxTree) -> Paste? {
        guard !clip.items.isEmpty, trees.indices.contains(file), trees.indices.contains(target.file),
              let start = CollectionTimeline(tree: trees[file], root: trees.first, at: offset)?.moment(at: offset) else { return nil }
        var proposed = trees
        var voice = target
        var used = Set(trees.flatMap(\.cues).map(\.label))
        var reserved = used.union(clip.items.map(\.label))
        var labels: [String] = []
        var snapped = false
        for item in clip.items {
            var label = item.label
            var command = item.command
            if used.contains(label) {
                var number = (reserved.compactMap { Int($0) }.max() ?? 0) + 1
                while reserved.contains(String(number)) { number += 1 }
                label = String(number)
                guard let quote = command.firstIndex(of: "\"") else { return nil }
                command = String(command[..<quote]) + "\"\(label)\""
            }
            guard let placed = insert(command: command, label: label, moment: start + item.moment,
                                      into: voice, trees: proposed, parse: parse), placed.existing == nil,
                  let edits = placed.edits[target.file] else { return nil }
            used.insert(label)
            reserved.insert(label)
            labels.append(label)
            snapped = snapped || placed.snapped
            let before = proposed[target.file]
            let after = parse(target.file, edits.apply(to: before.text))
            // Keep evaluated layout anchors valid for the next cue's timing.
            let anchors = StructuralEditing.layoutAnchorEditsInAfter(before: before, after: after, root: proposed[0])
            proposed[target.file] = parse(target.file, anchors.apply(to: after.text))
            voice.value = anchors.mapOffset(edits.mapOffset(voice.value.lowerBound))..<anchors.mapOffset(edits.mapOffset(voice.value.upperBound))
        }
        let before = trees[target.file].bytes, after = proposed[target.file].bytes
        var lower = 0
        while lower < min(before.count, after.count), before[lower] == after[lower] { lower += 1 }
        var oldEnd = before.count, newEnd = after.count
        while oldEnd > lower, newEnd > lower, before[oldEnd - 1] == after[newEnd - 1] { oldEnd -= 1; newEnd -= 1 }
        return Paste(edits: [target.file: [TextEdit(lower..<oldEnd, String(decoding: after[lower..<newEnd], as: UTF8.self))]],
                     labels: labels, file: target.file, snapped: snapped)
    }
}

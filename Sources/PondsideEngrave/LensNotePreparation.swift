import PondsideCore

/// Prepares an ordinary lens note command without TextKit, disk, or engraving.
/// Each queued intention resolves against the source left by its predecessor.
public actor LensNotePreparation {
    public struct Proposal: Sendable {
        public var edit: ScoreEdit
        public var tree: SyntaxTree
        public var lens: LensScoreWindow
    }
    private var roots: [ObjectIdentifier] = []
    private var timeless: Set<String> = []
    private var musicFree: Set<String> = []
    public init() {}

    public func prepare(_ action: InputAction, file: StructuralEditing.File, structure: SyntaxTree,
                        files: [SyntaxTree], ranges: [Range<Int>]) throws -> Proposal {
        try Task.checkCancellation()
        let source = file.tree
        let targets = SourceSelection(ranges: ranges).targets(in: source)
        let editor = ScoreEditor(source)
        let command: ScoreEdit?
        let changesLength: Bool
        switch action {
        case .move(let move): command = editor.move(events: targets.events, extraNotes: targets.notes, by: move); changesLength = false
        case .setDuration(let duration): command = editor.setDuration(events: targets.events, to: duration); changesLength = true
        case .toggleDot: command = editor.toggleDot(events: targets.events); changesLength = true
        case .toggleAccidental(let alteration): command = editor.toggleAccidental(alteration, events: targets.events, extraNotes: targets.notes, structure: structure); changesLength = false
        case .delete: command = editor.delete(events: targets.events); changesLength = true
        default: throw StructuralEditing.Failure("This command needs the score editor.")
        }
        guard var edit = command, !edit.isEmpty else { throw StructuralEditing.Failure("This note cannot be changed that way.") }
        var proposed = file.parse(edit.edits.apply(to: source.text))
        if source.text.contains("\\pondsideLayout") {
            let anchors = StructuralEditing.layoutAnchorEdits(before: source, after: proposed, root: structure)
            if !anchors.isEmpty, (edit.edits + anchors).normalized.isNonOverlapping {
                let moved = StructuralEditing.layoutAnchorEditsInAfter(before: source, after: proposed, root: structure)
                edit = ScoreEdit(name: edit.name, edits: edit.edits + anchors,
                                 selectionAnchors: edit.selectionAnchors.map { moved.mapOffset($0) })
                proposed = file.parse(edit.edits.apply(to: source.text))
            }
        }
        if changesLength, StructuralEditing.isManaged(structure) {
            let keys = files.map { ObjectIdentifier($0.root) }
            if keys != roots { roots = keys; timeless = TimelessCommands.names(in: files); musicFree = TimelessCommands.musicFree(in: files) }
            try StructuralEditing.verifyContentEdit(in: file.id, before: source, proposed: proposed,
                                                     root: structure, timeless: timeless, musicFree: musicFree)
        }
        try Task.checkCancellation()
        let selected = edit.selectionAnchors.compactMap { proposed.eventIndex(at: $0) }
        let first = selected.min().map { proposed.events[$0].range.lowerBound } ?? edit.edits[0].range.lowerBound
        let last = selected.max().map { proposed.events[$0].range.upperBound } ?? first
        let selection = first..<max(first, last)
        let authority = source.root === structure.root ? proposed : structure
        guard let lens = LensScoreBuilder.build(tree: proposed, selection: selection, structure: authority, selectedEvents: selected) else {
            throw StructuralEditing.Failure("The changed note cannot be shown in the notation lens.")
        }
        return Proposal(edit: edit, tree: proposed, lens: lens)
    }
}

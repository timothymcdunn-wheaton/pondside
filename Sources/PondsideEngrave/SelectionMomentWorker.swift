import PondsideCore

/// Keeps the source timeline out of selection callbacks. Reuse it while the
/// immutable source revisions are unchanged, including between collection notes.
public actor SelectionMomentWorker {
    private var roots: [ObjectIdentifier] = []
    private var moments: VoiceMoments?
    public init() {}

    public func moment(trees: [SyntaxTree], file: Int, event: Int?, collection: Int?) -> LensFraction? {
        guard !Task.isCancelled else { return nil }
        let keys = trees.map { ObjectIdentifier($0.root) }
        if keys != roots {
            roots = keys
            moments = VoiceMoments(trees: trees)
        }
        if let collection { return moments?.moment(file: file, offset: collection) }
        if let event { return moments?.event(file: file, index: event)?.onset }
        return nil
    }
}

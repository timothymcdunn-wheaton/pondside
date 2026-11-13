import PondsideCore

/// Serializes source-to-lens preparation, independently of engraving and disk
/// persistence. Cancelled queued requests do no work; callers still check their
/// source/selection revision before displaying the result.
public actor LensModelWorker {
    public init() {}

    public func prepare(tree: SyntaxTree, selection: Range<Int>, structure: SyntaxTree,
                        selectedEvents: [Int]) -> LensScoreWindow? {
        guard !Task.isCancelled else { return nil }
        return LensScoreBuilder.build(tree: tree, selection: selection, structure: structure,
                                      selectedEvents: selectedEvents)
    }
}

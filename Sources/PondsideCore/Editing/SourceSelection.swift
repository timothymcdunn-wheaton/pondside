/// Transient source selection. Ranges remain separate so gaps never become edit targets.
public struct SourceSelection: Sendable, Hashable {
    public let ranges: [Range<Int>]

    public init(ranges: [Range<Int>]) {
        var result: [Range<Int>] = []
        for range in ranges.filter({ !$0.isEmpty }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, last.overlaps(range) {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else { result.append(range) }
        }
        self.ranges = result.isEmpty ? [ranges.first ?? 0..<0] : result
    }

    public func targets(in tree: SyntaxTree) -> (events: [Int], notes: [Int]) {
        var events = Set<Int>(), notes = Set<Int>()
        for r in ranges {
            if !r.isEmpty, let e = tree.eventIndex(at: r.lowerBound), tree.events[e].kind == .chord,
               let n = tree.events[e].notes.first(where: {
                   let note = tree.notes[$0]
                   return note.role == .event && note.spelledRange.lowerBound <= r.lowerBound && r.upperBound <= note.spelledRange.upperBound
               }) {
                notes.insert(n)
            } else if r.isEmpty {
                if let e = tree.eventIndex(at: r.lowerBound), tree.events[e].range.upperBound > r.lowerBound || tree.events[e].range.isEmpty {
                    events.insert(e)
                }
            } else { events.formUnion(tree.eventIndices(overlapping: r)) }
        }
        notes = notes.filter { tree.notes[$0].event.map { !events.contains($0) } ?? true }
        return (events.sorted(), notes.sorted())
    }

    public func toggling(_ range: Range<Int>, in tree: SyntaxTree) -> SourceSelection {
        var current = ranges.filter { !$0.isEmpty }
        // A caret inside a note means that note, just as it does for editing.
        if current.isEmpty, let event = targets(in: tree).events.first { current = [tree.events[event].range] }
        if current.contains(where: { $0.lowerBound <= range.lowerBound && $0.upperBound >= range.upperBound }) {
            let remaining = current.flatMap { r -> [Range<Int>] in
                guard r.overlaps(range) else { return [r] }
                var pieces: [Range<Int>] = []
                if r.lowerBound < range.lowerBound { pieces.append(r.lowerBound..<range.lowerBound) }
                if r.upperBound > range.upperBound { pieces.append(range.upperBound..<r.upperBound) }
                return pieces
            }
            return SourceSelection(ranges: remaining.isEmpty ? [range.upperBound..<range.upperBound] : remaining)
        }
        return SourceSelection(ranges: current + [range])
    }
}

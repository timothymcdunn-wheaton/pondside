// Compile alongside PondsideCore with -O (see docs/TESTING.md).
// Optional arguments: root score.ly and the included voice file to measure.
import Foundation

@main
struct LensTiming {
    static func milliseconds(_ start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now).components
        return Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15
    }

    static func checkLookups(_ tree: SyntaxTree) {
        for i in 0..<300 {
            let lower = (i * 7919) % tree.bytes.count
            let upper = min(tree.bytes.count, lower + 1 + i % 200)
            let range = lower..<upper
            precondition(tree.eventIndices(overlapping: range) == tree.events.indices.filter { tree.events[$0].range.overlaps(range) })
        }
        for note in tree.notes.suffix(100) where note.role == .event {
            let range = note.spelledRange
            let actual = SourceSelection(ranges: [range]).targets(in: tree)
            let n = tree.notes.firstIndex { $0.role == .event && $0.spelledRange.lowerBound <= range.lowerBound && range.upperBound <= $0.spelledRange.upperBound }
            if let n, let e = tree.notes[n].event, tree.events[e].kind == .chord {
                precondition(actual.events.isEmpty && actual.notes == [n])
            } else {
                precondition(actual.events == tree.eventIndices(overlapping: range) && actual.notes.isEmpty)
            }
        }
    }

    static func run(_ label: String, root: SyntaxTree, source: SyntaxTree) {
        checkLookups(source)
        let target = source.events.count / 2
        let range = source.events[target].range
        var samples: [Double] = []
        var window: LensScoreWindow!
        for _ in 0..<9 {
            let start = ContinuousClock.now
            window = LensScoreBuilder.build(tree: source, selection: range, structure: root)
            samples.append(milliseconds(start))
            precondition(window != nil && window.targetEvent == target)
        }
        let xml = window.xml
        let start = ContinuousClock.now
        for _ in 0..<10_000 {
            precondition(window.select(target: target, selected: [target], selection: range, tree: source))
        }
        let selection = milliseconds(start) / 10_000
        precondition(window.xml == xml)
        print(String(format: "%@: %d bytes, %d events; model median %.3f ms, max %.3f ms; cached selection %.4f ms",
                     label, source.bytes.count, source.events.count, samples.sorted()[4], samples.max()!, selection))
    }

    static func main() throws {
        for count in [100, 1_000, 4_000] {
            // Deliberately lacks the contract helper. Preview must never audit
            // the whole project or refuse useful notation during source edits.
            let definitions = (0..<count).map { "\(StructuralEditing.name($0)) = { \\time 4/4 s1 }" }
            let root = SyntaxTree(StructuralEditing.marker + "\n" + definitions.joined(separator: "\n"))
            let wrappers = (0..<count).map {
                "\\pondsideMeasure \\\(StructuralEditing.name($0)) { " + ($0 % 3 == 0 ? "R1" : "c'4 d' e' f'") + " }"
            }
            let source = SyntaxTree("music = {\n" + wrappers.joined(separator: "\n") + "\n}")
            run("\(count) managed bars", root: root, source: source)
        }
        if CommandLine.arguments.count == 3 {
            let root = SyntaxTree(try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8))
            let source = SyntaxTree(try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8))
            run("reference", root: root, source: source)
        }
    }
}

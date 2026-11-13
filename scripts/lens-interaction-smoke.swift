// Standalone regression/timing driver; compile with the three Engrave worker
// sources and PondsideCore.o as documented in docs/TESTING.md. No XCTest needed.
import Foundation
import PondsideCore

@main
struct LensInteractionSmoke {
    static func milliseconds(_ start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now).components
        return Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15
    }

    static func main() async throws {
        var map = EngravingMap(engraved: "abcdefghij", current: "abcdefghij")
        map.recordReplacement(in: 7..<8, newLength: 3)
        map.recordReplacement(in: 1..<2, newLength: 2)
        precondition(map.currentOffset(forEngraved: 4) == 5 && map.currentOffset(forEngraved: 9) == 12)
        precondition(map.engravedOffset(forCurrent: 5) == 4 && map.engravedOffset(forCurrent: 12) == 9)
        map.recordReplacement(in: 0..<1, newLength: 0)
        precondition(map.engravedOffset(forCurrent: 11) == 9)
        let text = "% 𝄞\n{ c'4 }"
        let source = SourcePresentation.prepare(tree: SyntaxTree(text), engraved: text, positions: [.init(line: 2, character: 2)])
        precondition(source.links.first?.offset == 7 && source.syntax.first?.range == 0..<4)

        let momentWorker = SelectionMomentWorker()
        for (text, expected) in [("{ c'4 \\collection { d' e' } s2. }", LensFraction(1, 4)),
                                 ("{ c'2 \\collection { d' e' } s2 }", LensFraction(1, 2))] {
            let tree = SyntaxTree(text)
            let collection = tree.collections[0]
            for event in collection.events {
                let moment = await momentWorker.moment(trees: [tree], file: 0, event: event, collection: collection.command.lowerBound)
                precondition(moment == expected)
            }
        }

        let worker = LensNotePreparation()
        let original = "music = { \\collection { c' d' e' } s1 }"
        var tree = SyntaxTree(original)
        var inverses: [[TextEdit]] = []
        for _ in 0..<3 {
            let event = tree.collections[0].events[1]
            let value = try await worker.prepare(.move(.step(1)), file: .init(id: "score", tree: tree), structure: tree,
                                                 files: [tree], ranges: [tree.events[event].range])
            inverses.append(value.edit.edits.inverse(original: tree.bytes))
            precondition(value.tree.collections.count == 1 && value.lens.selected.count == 1)
            tree = value.tree
        }
        precondition(tree.notes[tree.events[tree.collections[0].events[1]].notes[0]].absolute.step == 4)
        var restored = tree.text
        for inverse in inverses.reversed() { restored = inverse.apply(to: restored) }
        precondition(restored == original)
        let frozen = tree
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await worker.prepare(.move(.step(1)), file: .init(id: "score", tree: frozen), structure: frozen,
                                             files: [frozen], ranges: [frozen.events[0].range])
        }
        do { _ = try await cancelled.value; preconditionFailure("Cancelled preparation ran") }
        catch is CancellationError { }

        let unmanaged = "\\score { \\new Staff { c'4 d'4 e'2 | f'1 } }"
        let changes = try StructuralEditing.migrate([.init(id: "score", tree: SyntaxTree(unmanaged))], root: "score", sharedBreaks: true)
        let managed = SyntaxTree(changes.flatMap(\.edits).apply(to: unmanaged))
        let event = managed.events.firstIndex { !$0.notes.isEmpty }!
        do {
            _ = try await worker.prepare(.setDuration(DurationValue(text: "1")!), file: .init(id: "score", tree: managed),
                                         structure: managed, files: [managed], ranges: [managed.events[event].range])
            preconditionFailure("Metered overflow was accepted")
        } catch is StructuralEditing.Overflow { }
        print("PASS: repeated collection edits, exact inverse restoration, cancellation, strict meter overflow, Unicode decoration, incremental maps, anchor revision changes")

        if CommandLine.arguments.count == 3 {
            let root = SyntaxTree(try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8))
            var voice = SyntaxTree(try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8))
            precondition(!voice.collections.isEmpty)
            let collectionIndex = voice.collections.count / 2
            var samples: [Double] = []
            for _ in 0..<20 {
                let event = voice.collections[collectionIndex].events[1]
                let start = ContinuousClock.now
                let value = try await worker.prepare(.move(.step(1)), file: .init(id: "voice", tree: voice), structure: root,
                                                     files: [root, voice], ranges: [voice.events[event].range])
                samples.append(milliseconds(start))
                voice = value.tree
            }
            print(String(format: "Reference pitch preparation (worker): median %.3f ms, max %.3f ms", samples.sorted()[10], samples.max()!))
            var start = ContinuousClock.now
            for _ in 0..<10_000 { precondition(!voice.collections.isEmpty) }
            print(String(format: "Cached collections lookup: %.6f ms", milliseconds(start) / 10_000))
            let collection = voice.collections[collectionIndex]
            start = .now
            _ = await momentWorker.moment(trees: [root, voice], file: 1, event: nil, collection: collection.command.lowerBound)
            print(String(format: "Cold anchor (worker): %.3f ms", milliseconds(start)))
        }
    }
}

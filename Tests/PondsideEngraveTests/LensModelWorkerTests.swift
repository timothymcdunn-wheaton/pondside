import XCTest
import PondsideCore
@testable import PondsideEngrave

final class LensModelWorkerTests: XCTestCase {
    func testCancelledRequestDoesNotBuildWindow() async {
        let worker = LensModelWorker()
        let tree = SyntaxTree("{ c'4 d' e' f' }")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await worker.prepare(tree: tree, selection: tree.events[0].range, structure: tree, selectedEvents: [0])
        }
        let result = await task.value
        XCTAssertNil(result)
    }

    func testWorkerUsesEachRequestsSourceAndSelection() async throws {
        let worker = LensModelWorker()
        for text in ["{ c'4 d' e' f' }", "{ c'8 d' e' f' g' a' b' c'' }"] {
            let tree = SyntaxTree(text)
            let target = tree.events.count - 1
            let result = await worker.prepare(tree: tree, selection: tree.events[target].range,
                                              structure: tree, selectedEvents: [0, target])
            let window = try XCTUnwrap(result)
            XCTAssertEqual(window.targetEvent, target)
            XCTAssertEqual(window.selected, [0, target])
            XCTAssertEqual(window.events.count, tree.events.count)
        }
    }
}

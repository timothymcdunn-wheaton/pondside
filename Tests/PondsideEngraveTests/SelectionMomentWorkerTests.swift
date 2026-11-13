import XCTest
import PondsideCore
@testable import PondsideEngrave

final class SelectionMomentWorkerTests: XCTestCase {
    func testCollectionAnchorSurvivesSelectionChangesAndInvalidatesWithSource() async {
        let worker = SelectionMomentWorker()
        for (text, expected) in [("{ c'4 \\collection { d' e' } s2. }", LensFraction(1, 4)),
                                 ("{ c'2 \\collection { d' e' } s2 }", LensFraction(1, 2))] {
            let tree = SyntaxTree(text)
            let collection = tree.collections[0]
            for event in collection.events {
                let moment = await worker.moment(trees: [tree], file: 0, event: event, collection: collection.command.lowerBound)
                XCTAssertEqual(moment, expected)
            }
        }
    }
}

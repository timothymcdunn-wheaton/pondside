import XCTest
@testable import PondsideEngrave

final class HyperlinkStripperTests: XCTestCase {
    private func strip(_ chunks: [String]) -> String {
        var s = HyperlinkStripper()
        var out: [UInt8] = []
        for chunk in chunks { out += s.filter(ArraySlice(Array(chunk.utf8))) }
        return String(decoding: out, as: UTF8.self)
    }

    func testKeepsLinkTextWithBothTerminators() {
        XCTAssertEqual(strip(["see \u{1B}]8;;file:///a\u{07}a.swift\u{1B}]8;;\u{07} ok"]), "see a.swift ok")
        XCTAssertEqual(strip(["\u{1B}]8;id=1;https://x\u{1B}\\x\u{1B}]8;;\u{1B}\\!"]), "x!")
    }

    func testOtherEscapesPassThrough() {
        let text = "\u{1B}[4mU\u{1B}[24m \u{1B}]0;title\u{07}\u{1B}]88\u{1B}\u{1B}[0m"
        XCTAssertEqual(strip([text]), text)
    }

    func testSequencesSplitAcrossReads() {
        let whole = "a\u{1B}]8;;file:///b\u{1B}\\b\u{1B}]8;;\u{1B}\\c\u{1B}[1m"
        let bytes = Array(whole.utf8)
        for cut in 1..<bytes.count {
            var s = HyperlinkStripper()
            let out = s.filter(bytes[..<cut]) + s.filter(bytes[cut...])
            XCTAssertEqual(String(decoding: out, as: UTF8.self), "abc\u{1B}[1m", "cut at \(cut)")
        }
    }
}

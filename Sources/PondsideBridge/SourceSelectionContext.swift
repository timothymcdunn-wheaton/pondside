import Foundation

/// Frozen source selection for a LilyPond request. Offsets are UTF-16, as in
/// NSTextView; separate ranges never implicitly select the gaps between them.
public enum SourceSelectionContext {
    public static func make(score: URL, file: URL, text: String, ranges: [NSRange],
                            diagnostics: JSONValue = .array([])) -> JSONValue? {
        let ns = text as NSString
        let selected = ranges.filter {
            $0.location != NSNotFound && $0.location >= 0 && $0.length > 0
                && $0.location <= ns.length && $0.length <= ns.length - $0.location
        }.sorted { $0.location < $1.location }
        guard selected.contains(where: { ns.substring(with: $0).contains { !$0.isWhitespace } }) else { return nil }
        let all = text.components(separatedBy: "\n")
        func numbered(_ first: Int, _ last: Int) -> String {
            (max(1, first)...min(all.count, last)).map { "\($0)| \(all[$0 - 1])" }.joined(separator: "\n")
        }
        let selections: [JSONValue] = selected.map { range in
            let first = ns.substring(to: range.location).filter { $0 == "\n" }.count + 1
            var end = NSMaxRange(range)
            while end > range.location, ns.character(at: end - 1) == 10 { end -= 1 }
            let last = max(first, ns.substring(to: max(range.location, end - 1)).filter { $0 == "\n" }.count + 1)
            return .object([
                "location_utf16": .number(Double(range.location)), "length_utf16": .number(Double(range.length)),
                "from_line": .number(Double(first)), "to_line": .number(Double(last)),
                "text": .string(ns.substring(with: range)),
                "lines": .string(numbered(first, last)),
                "around": .string(numbered(first - 20, last + 20)),
            ])
        }
        return .object([
            "scope": "source-selection", "score": .string(score.path),
            "requested_file": .string(file.path), "selections": .array(selections),
            "diagnostics": diagnostics,
            "contract": .string(ScoreContract.notice),
        ])
    }
}

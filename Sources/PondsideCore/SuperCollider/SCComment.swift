/// ⌘/ in the SuperCollider pane: comments the selected lines out with `//`,
/// or back in when every one of them already is, as the SuperCollider IDE
/// does. The `// ` goes at the lines' shared indent, so a commented block
/// keeps its shape; blank lines are left alone.
public enum SCComment {
    /// `text` with the lines that `lines` (0-based) covers toggled.
    public static func toggle(_ text: String, lines: ClosedRange<Int>) -> String {
        var all = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !all.isEmpty else { return text }
        let range = max(0, lines.lowerBound)...min(all.count - 1, max(0, lines.upperBound))
        func indent(_ s: String) -> Int { s.prefix { $0 == " " || $0 == "\t" }.count }
        func blank(_ s: String) -> Bool { s.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" } }
        let content = range.filter { !blank(all[$0]) }
        guard !content.isEmpty else { return text }
        let commented = content.allSatisfy { all[$0].dropFirst(indent(all[$0])).hasPrefix("//") }
        if commented {
            for i in content {
                let line = all[i]
                let head = line.prefix(indent(line))
                var rest = line.dropFirst(indent(line)).dropFirst(2)
                if rest.first == " " { rest = rest.dropFirst() }
                all[i] = String(head) + String(rest)
            }
        } else {
            let column = content.map { indent(all[$0]) }.min() ?? 0
            for i in content {
                let line = all[i]
                all[i] = String(line.prefix(column)) + "// " + String(line.dropFirst(column))
            }
        }
        return all.joined(separator: "\n")
    }
}

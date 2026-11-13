import Foundation
import PondsideEngrave

extension MCPServer {
    /// Disk snapshots match the guarded edit tools. Never substitute checkpoint
    /// text or event summaries for the actual source that will be edited.
    func readSource(_ args: JSONValue) throws -> JSONValue {
        guard role != .patch else { throw ToolFailure("read_source is a score-agent tool") }
        guard let rootPath = args["root"]?.string else { throw ToolFailure("Give root, the root .ly score") }
        let root = SourceGraph.canonical(try path(["file": .string(rootPath)]))
        guard root.pathExtension.lowercased() == "ly" else { throw ToolFailure("root must be a .ly score") }
        let graph = SourceGraph.load(root: root)
        let files = graph.files.filter { ["ly", "ily"].contains($0.url.pathExtension.lowercased()) }
        func lineCount(_ text: String) -> Int { text.components(separatedBy: "\n").count }
        guard args["file"] != nil else {
            guard args["from_line"] == nil, args["to_line"] == nil else {
                throw ToolFailure("Give file when requesting line ranges")
            }
            return ["root": .string(root.path), "files": .array(files.map {
                ["file": .string($0.url.path), "line_count": .number(Double(lineCount($0.text)))]
            }), "unresolved": .array(graph.unresolved.map { .string($0) })]
        }
        let source = SourceGraph.canonical(try path(args))
        guard files.contains(where: { $0.url == source }) else {
            throw ToolFailure("file must be a .ly/.ily in root's existing include graph")
        }
        let text = try String(contentsOf: source, encoding: .utf8)
        let lines = text.components(separatedBy: "\n")
        let first = args["from_line"]?.int ?? 1
        guard first >= 1, first <= lines.count else { throw ToolFailure("from_line is outside the file") }
        let last = args["to_line"]?.int ?? min(lines.count, first + min(199, lines.count - first))
        guard last >= first, last <= lines.count, last - first < 500 else {
            throw ToolFailure("Read 1–500 existing lines per call; follow next_line for more")
        }
        let selected = lines[(first - 1)..<last]
        // Include the final newline of a non-final range, so text can be
        // used verbatim as an exact old guard, including CRLF and blank lines.
        let exact = selected.joined(separator: "\n") + (last < lines.count ? "\n" : "")
        let numbered = zip(first...last, selected).map { "\($0)| \($1)" }.joined(separator: "\n")
        return ["root": .string(root.path), "file": .string(source.path),
                "line_count": .number(Double(lines.count)), "from_line": .number(Double(first)),
                "to_line": .number(Double(last)), "text": .string(exact), "numbered": .string(numbered),
                "next_line": last < lines.count ? .number(Double(last + 1)) : .null]
    }
}

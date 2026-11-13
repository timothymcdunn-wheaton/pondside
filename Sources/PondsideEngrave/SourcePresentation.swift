import PondsideCore

/// Disposable page/source decoration prepared independently of lens feedback.
public struct SourcePresentation: Sendable {
    public enum Kind: Sendable { case command, comment, string, number, scheme, punctuation }
    public struct SyntaxRun: Sendable {
        public var range: Range<Int>
        public var kind: Kind
    }
    public struct Link: Sendable {
        public var offset: Int
        public var position: SourcePosition
    }
    public var map: EngravingMap?
    public var links: [Link]
    public var syntax: [SyntaxRun]

    public static func prepare(tree: SyntaxTree, engraved: String?, positions: [SourcePosition]) -> SourcePresentation {
        let map = engraved.map { EngravingMap(engraved: $0, current: tree.text) }
        let links = positions.compactMap { position in
            map?.engravedOffset(of: position).map { Link(offset: $0, position: position) }
        }.sorted { $0.offset < $1.offset }
        var utf16At = [Int](repeating: 0, count: tree.bytes.count + 1)
        var u8 = 0, u16 = 0
        for scalar in tree.text.unicodeScalars {
            let n8 = scalar.utf8.count
            for k in 0..<n8 { utf16At[u8 + k] = u16 }
            u8 += n8
            u16 += scalar.utf16.count
        }
        utf16At[u8] = u16
        var syntax: [SyntaxRun] = []
        tree.root.forEachLeaf { leaf in
            let kind: Kind
            switch leaf.kind {
            case .lineComment, .blockComment: kind = .comment
            case .command, .escapedPunct: kind = .command
            case .string: kind = .string
            case .number, .dot: kind = .number
            case .hash, .schemeText, .embeddedOpen, .embeddedClose: kind = .scheme
            case .openBrace, .closeBrace, .openSimultaneous, .closeSimultaneous, .barCheck: kind = .punctuation
            default: return
            }
            syntax.append(SyntaxRun(range: utf16At[leaf.range.lowerBound]..<utf16At[leaf.range.upperBound], kind: kind))
        }
        return SourcePresentation(map: map, links: links, syntax: syntax)
    }
}

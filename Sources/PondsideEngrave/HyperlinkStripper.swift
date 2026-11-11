/// Removes OSC 8 hyperlink sequences (`ESC ] 8 ; params ; uri ST`) from a
/// terminal byte stream, keeping the link text.
///
/// The terminal pane's SwiftTerm 1.5 marks a link through to the end of
/// the line, and across every row in between, once the screen has
/// scrollback. Agents' TUIs (Claude Code) wrap every path in a link and
/// redraw in place, so the whole pane ended up underlined. Sequences may
/// be split across reads, so the stripper keeps state between chunks.
public struct HyperlinkStripper: Sendable {
    private enum State: Sendable {
        case text
        /// Bytes of a possible `ESC ] 8 ;` prefix seen so far.
        case prefix([UInt8])
        case inLink
        /// An `ESC` inside a link: `\` ends it (ST).
        case inLinkEscape
    }

    private static let introducer: [UInt8] = [0x1B, 0x5D, 0x38, 0x3B] // ESC ] 8 ;
    private var state = State.text

    public init() {}

    public mutating func filter(_ input: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(input.count)
        for byte in input {
            switch state {
            case .text:
                if byte == 0x1B { state = .prefix([byte]) } else { out.append(byte) }
            case .prefix(var seen):
                seen.append(byte)
                if seen == Self.introducer {
                    state = .inLink
                } else if seen == Array(Self.introducer.prefix(seen.count)) {
                    state = .prefix(seen)
                } else {
                    // Not a link: pass it on; a new ESC may start one.
                    out.append(contentsOf: seen.dropLast())
                    if byte == 0x1B { state = .prefix([byte]) } else { out.append(byte); state = .text }
                }
            case .inLink:
                if byte == 0x07 { state = .text } else if byte == 0x1B { state = .inLinkEscape }
            case .inLinkEscape:
                if byte == 0x5C { state = .text } else if byte != 0x1B { state = .inLink }
            }
        }
        return out
    }
}

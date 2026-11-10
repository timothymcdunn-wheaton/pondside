/// Re-indents SuperCollider code by its brackets, as the SuperCollider IDE
/// does: one level per open `(`, `[` or `{`, a line that starts by closing
/// steps back, and a top-level `(` … `)` block on lines of its own (how a
/// patch's blocks are written) adds no level. Text inside a multi-line string
/// or comment is left as it is, and blank lines stay empty.
public enum SCIndent {
    /// `text` with the lines that `lines` (0-based) covers re-indented;
    /// all of them when nil. The indent unit is the file's: a tab when a line
    /// starts with one, else four spaces.
    public static func reindent(_ text: String, lines: ClosedRange<Int>? = nil) -> String {
        let u = Array(text.utf16)
        let tokens = SCLexer.tokenize(u)
        // Line starts (UTF-16 offsets).
        var starts = [0]
        for (i, c) in u.enumerated() where c == 0x0A { starts.append(i + 1) }
        let unit: [UInt16] = starts.contains { $0 < u.count && u[$0] == 0x09 } ? [0x09] : Array("    ".utf16)

        func lineIndex(_ offset: Int) -> Int {
            var lo = 0, hi = starts.count - 1
            while lo < hi { let mid = (lo + hi + 1) / 2; if starts[mid] <= offset { lo = mid } else { hi = mid - 1 } }
            return lo
        }
        // Per line: the depth at its start, closers it starts with, and whether it starts inside a token.
        var depthAt = [Int](repeating: 0, count: starts.count)
        var leadingClosers = [Int](repeating: 0, count: starts.count)
        var insideToken = [Bool](repeating: false, count: starts.count)
        // Per open bracket: the line it opened on, or nil when it adds no level.
        // A level is a line with brackets still open: `({` on one line is one.
        var stack: [Int?] = []
        var depth: Int { Set(stack.compactMap { $0 }).count }
        var line = 0
        var firstOnLine = true
        func soleOnLine(_ t: SCToken) -> Bool {
            let l = lineIndex(t.range.lowerBound)
            let end = l + 1 < starts.count ? starts[l + 1] - 1 : u.count
            let before = u[starts[l]..<t.range.lowerBound].allSatisfy { $0 == 0x20 || $0 == 0x09 }
            let after = u[t.range.upperBound..<max(t.range.upperBound, end)].allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
            return t.range.lowerBound == starts[l] && before && after
        }
        for t in tokens {
            // Lines that begin before this token: record their state.
            while line + 1 < starts.count, starts[line + 1] <= t.range.lowerBound {
                line += 1
                depthAt[line] = depth
                firstOnLine = true
            }
            // A token spanning line starts (a string or comment over lines).
            if t.kind == .string || t.kind == .comment || t.kind == .symbol {
                var l = lineIndex(t.range.lowerBound) + 1
                while l < starts.count, starts[l] < t.range.upperBound { insideToken[l] = true; l += 1 }
            }
            if t.kind == .whitespace { continue }
            switch t.kind {
            case .openParen, .openBracket, .openBrace:
                let counts = !(t.kind == .openParen && depth == 0 && soleOnLine(t))
                stack.append(counts ? lineIndex(t.range.lowerBound) : nil)
            case .closeParen, .closeBracket, .closeBrace:
                let before = depth
                let opened = stack.popLast() ?? nil
                if opened != nil, firstOnLine { leadingClosers[line] += before - depth }
            default: break
            }
            if t.kind != .closeParen && t.kind != .closeBracket && t.kind != .closeBrace { firstOnLine = false }
        }
        while line + 1 < starts.count { line += 1; depthAt[line] = depth }

        let wanted = lines ?? 0...(starts.count - 1)
        var out: [UInt16] = []
        out.reserveCapacity(u.count)
        for l in starts.indices {
            let end = l + 1 < starts.count ? starts[l + 1] : u.count
            let body = Array(u[starts[l]..<end])
            guard wanted.contains(l), !insideToken[l] else { out += body; continue }
            let content = body.drop { $0 == 0x20 || $0 == 0x09 }
            if content.allSatisfy({ $0 == 0x0A || $0 == 0x0D }) { out += content; continue }
            let level = max(0, depthAt[l] - leadingClosers[l])
            for _ in 0..<level { out += unit }
            out += content
        }
        return String(decoding: out, as: UTF16.self)
    }
}

/// Whether SuperCollider code is plainly unfinished: a bracket left open or
/// closed by the wrong kind, or a string, symbol or comment that never ends.
/// Cheap (the lexer only), for skipping a mix render while someone types; a
/// subtler syntax error still reaches sclang, which keeps the last mix.
public enum SCBalance {
    public static func isUnfinished(_ text: String) -> Bool {
        let u = Array(text.utf16)
        var stack: [SCTokenKind] = []
        for t in SCLexer.tokenize(u) {
            switch t.kind {
            case .openParen, .openBracket, .openBrace: stack.append(t.kind)
            case .closeParen, .closeBracket, .closeBrace:
                let open: SCTokenKind = t.kind == .closeParen ? .openParen : t.kind == .closeBracket ? .openBracket : .openBrace
                guard stack.popLast() == open else { return true }
            case .string, .symbol:
                // Quoted ones end with their quote (`\name` symbols have none).
                let q = u[t.range.lowerBound]
                if q == 0x22 || q == 0x27 {
                    guard t.range.count >= 2, u[t.range.upperBound - 1] == q else { return true }
                    var slashes = 0, i = t.range.upperBound - 2
                    while i > t.range.lowerBound, u[i] == 0x5C { slashes += 1; i -= 1 }
                    if slashes % 2 == 1 { return true }
                }
            case .comment:
                if u[t.range.lowerBound + 1] == 0x2A, !(t.range.count >= 4 && u[t.range.upperBound - 2] == 0x2A && u[t.range.upperBound - 1] == 0x2F) { return true }
            default: break
            }
        }
        return !stack.isEmpty
    }
}

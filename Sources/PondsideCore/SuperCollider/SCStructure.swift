/// Structural diagnostics without evaluating SuperCollider code. The lexer
/// keeps brackets in strings, symbols, characters and comments out of the stack.
public enum SCStructure {
    /// UTF-16 offset and 1-based line/column, matching the lexer.
    public struct Position: Sendable, Hashable {
        public var offset: Int
        public var line: Int
        public var column: Int
    }

    public struct Issue: Sendable, Hashable {
        /// Where to take the user: the unclosed opener, or unexpected closer.
        public var position: Position
        public var message: String
    }

    /// The first incompatible closer, an unterminated literal/comment, or
    /// the innermost opener still awaiting a closer at EOF. Stop at one issue
    /// because later unmatched brackets may be consequences of the first.
    public static func issue(in text: String) -> Issue? {
        let u = Array(text.utf16)
        let tokens = SCLexer.tokenize(u)
        var cursor = 0, line = 1, column = 1
        func position(_ offset: Int) -> Position {
            while cursor < offset {
                if u[cursor] == 10 { line += 1; column = 1 } else { column += 1 }
                cursor += 1
            }
            return Position(offset: offset, line: line, column: column)
        }
        var stack: [(character: String, expected: String, position: Position)] = []
        for token in tokens {
            let at = position(token.range.lowerBound)
            switch token.kind {
            case .openParen: stack.append(("(", ")", at))
            case .openBrace: stack.append(("{", "}", at))
            case .openBracket: stack.append(("[", "]", at))
            case .closeParen, .closeBrace, .closeBracket:
                let found = String(decoding: u[token.range], as: UTF16.self)
                guard let opening = stack.last else {
                    return Issue(position: at, message: "Unexpected '\(found)' at line \(at.line), column \(at.column); no matching opening bracket.")
                }
                guard found == opening.expected else {
                    return Issue(position: opening.position,
                        message: "Unclosed '\(opening.character)' opened at line \(opening.position.line), column \(opening.position.column): expected '\(opening.expected)' before '\(found)' at line \(at.line), column \(at.column).")
                }
                stack.removeLast()
            case .string, .symbol:
                let quote = u[token.range.lowerBound]
                guard quote == 34 || quote == 39 else { continue }
                var i = token.range.lowerBound + 1
                while i < token.range.upperBound {
                    if u[i] == quote { break }
                    i += u[i] == 92 ? 2 : 1
                }
                if i >= token.range.upperBound {
                    return Issue(position: at, message: "Unterminated \(quote == 34 ? "string" : "quoted symbol") opened at line \(at.line), column \(at.column).")
                }
            case .comment where token.range.count >= 2 && u[token.range.lowerBound + 1] == 42:
                var depth = 0, i = token.range.lowerBound
                while i + 1 < token.range.upperBound {
                    if u[i] == 47, u[i + 1] == 42 { depth += 1; i += 2 }
                    else if u[i] == 42, u[i + 1] == 47 { depth -= 1; i += 2 }
                    else { i += 1 }
                }
                if depth > 0 {
                    return Issue(position: at, message: "Unterminated block comment opened at line \(at.line), column \(at.column); expected '*/'.")
                }
            default: break
            }
        }
        if let opening = stack.last {
            return Issue(position: opening.position,
                message: "Unclosed '\(opening.character)' opened at line \(opening.position.line), column \(opening.position.column): expected '\(opening.expected)' before the end of the file.")
        }
        return nil
    }
}

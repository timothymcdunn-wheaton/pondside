extension SCCompletion {
    private struct FunctionReference {
        var start: Int
        var key: String
        var display: String
        var environment: Bool
    }

    /// A named variable, or a chain of literal dictionary keys. Normalize
    /// dot/quoted-symbol spelling so modules can use either at the call site.
    private static func functionReference(endingAt end: Int, tokens: [SCToken], u: [UInt16]) -> FunctionReference? {
        guard end >= 0 else { return nil }
        func word(_ i: Int) -> String { String(decoding: u[tokens[i].range], as: UTF16.self) }
        var baseEnd = end
        var keys: [String] = []
        while baseEnd >= 0 {
            if tokens[baseEnd].kind == .closeBracket, baseEnd >= 3,
               tokens[baseEnd - 2].kind == .openBracket, tokens[baseEnd - 1].kind == .symbol {
                let symbol = word(baseEnd - 1)
                let key = symbol.first == "\\" ? String(symbol.dropFirst()) : String(symbol.dropFirst().dropLast())
                guard isIdentifier(key) else { return nil }
                keys.append(key)
                baseEnd -= 3
            } else if tokens[baseEnd].kind == .identifier, baseEnd >= 2, word(baseEnd - 1) == "." {
                keys.append(word(baseEnd))
                baseEnd -= 2
            } else { break }
        }
        guard baseEnd >= 0, [.identifier, .environment].contains(tokens[baseEnd].kind) else { return nil }
        let key = word(baseEnd) + keys.reversed().map { "[" + $0 + "]" }.joined()
        let display = tokens[baseEnd...end].map { String(decoding: u[$0.range], as: UTF16.self) }.joined()
        return FunctionReference(start: baseEnd, key: key, display: display, environment: tokens[baseEnd].kind == .environment)
    }

    /// Resolve literal function assignments in the visible lexical scopes.
    static func localFunction(call open: Int, tokens: [SCToken], u: [UInt16],
                              functions: [String: SCClassLibrary.Method]) -> SCClassLibrary.Method? {
        func word(_ i: Int) -> String { String(decoding: u[tokens[i].range], as: UTF16.self) }
        var target = open - 1
        let invocation = word(target) == "." ? "" : "value"
        if word(target) == "." { target -= 1 }
        else if target >= 1, word(target) == "value", word(target - 1) == "." { target -= 2 }
        else { return nil }
        guard let reference = functionReference(endingAt: target, tokens: tokens, u: u) else { return nil }
        var scopes: [Int] = []
        var assignments: [(reference: FunctionReference, value: Int, scope: [Int])] = []
        // Keep scope paths only for matching assignments, rather than copying
        // one for every token on every request.
        for i in 0..<reference.start {
            if word(i) == "=", i > 0, i + 1 < reference.start, word(i + 1) != "=",
               let assigned = functionReference(endingAt: i - 1, tokens: tokens, u: u), assigned.key == reference.key {
                assignments.append((assigned, i + 1, scopes))
            }
            switch tokens[i].kind {
            case .openBrace, .openParen, .openBracket: scopes.append(i)
            case .closeBrace, .closeParen, .closeBracket: if !scopes.isEmpty { scopes.removeLast() }
            default: break
            }
        }
        var found = reference.environment ? functions[reference.key] : nil
        if found != nil { found?.name = invocation; found?.owner = reference.display }
        var bestDepth = -1
        for assignment in assignments {
            let path = assignment.reference.environment ? [] : assignment.scope
            guard scopes.starts(with: path), path.count >= bestDepth else { continue }
            bestDepth = path.count
            found = nil
            guard tokens[assignment.value].kind == .openBrace,
                  let arguments = functionArguments(after: assignment.value, tokens: tokens, u: u) else { continue }
            found = .init(name: invocation, owner: reference.display, isClassMethod: true, arguments: arguments)
        }
        return found
    }

    /// Literal environment-function exports, available across project modules.
    /// Local variables stay local to their own source buffer.
    public static func environmentFunctions(in text: String) -> [String: SCClassLibrary.Method] {
        let u = Array(text.utf16)
        let tokens = SCLexer.tokenize(u).filter { $0.kind != .whitespace && $0.kind != .comment }
        guard tokens.count >= 3 else { return [:] }
        func word(_ i: Int) -> String { String(decoding: u[tokens[i].range], as: UTF16.self) }
        var result: [String: SCClassLibrary.Method] = [:]
        for i in 1..<(tokens.count - 1) where word(i) == "=" && word(i + 1) != "=" {
            guard let reference = functionReference(endingAt: i - 1, tokens: tokens, u: u), reference.environment else { continue }
            result.removeValue(forKey: reference.key)
            guard tokens[i + 1].kind == .openBrace,
                  let arguments = functionArguments(after: i + 1, tokens: tokens, u: u) else { continue }
            result[reference.key] = .init(name: "value", owner: reference.display, isClassMethod: true, arguments: arguments)
        }
        return result
    }

    static func functionArguments(after brace: Int, tokens: [SCToken], u: [UInt16]) -> [SCClassLibrary.Argument]? {
        func word(_ i: Int) -> String { String(decoding: u[tokens[i].range], as: UTF16.self) }
        let start = brace + 1
        guard start < tokens.count else { return nil }
        let header = word(start)
        if header != "|", header != "arg" { return [] }
        let terminator = header == "|" ? "|" : ";"
        var arguments: [SCClassLibrary.Argument] = []
        var segment = start + 1
        var depth = 0
        var i = segment
        while i < tokens.count {
            let s = word(i)
            if depth == 0, s == "," || s == terminator {
                guard segment < i else { return s == terminator && arguments.isEmpty ? [] : nil }
                var nameIndex = segment
                if word(nameIndex) == "*" { nameIndex += 1 }
                guard nameIndex < i, tokens[nameIndex].kind == .identifier else { return nil }
                var value: String?
                if nameIndex + 1 < i {
                    guard word(nameIndex + 1) == "=", nameIndex + 2 < i else { return nil }
                    value = String(decoding: u[tokens[nameIndex + 2].range.lowerBound..<tokens[i - 1].range.upperBound], as: UTF16.self)
                }
                arguments.append(.init(name: (nameIndex == segment ? "" : "*") + word(nameIndex), defaultValue: value))
                if s == terminator { return arguments }
                segment = i + 1
            } else {
                switch tokens[i].kind {
                case .openParen, .openBracket, .openBrace: depth += 1
                case .closeParen, .closeBracket, .closeBrace:
                    guard depth > 0 else { return nil }
                    depth -= 1
                default: break
                }
            }
            i += 1
        }
        return nil
    }
}

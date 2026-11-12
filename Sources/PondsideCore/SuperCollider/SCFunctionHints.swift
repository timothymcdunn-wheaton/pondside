extension SCCompletion {
    /// Resolve literal function assignments in the visible lexical scopes.
    /// This intentionally uses source, so unevaluated edits work too.
    static func localFunction(call open: Int, tokens: [SCToken], u: [UInt16]) -> SCClassLibrary.Method? {
        func word(_ i: Int) -> String { String(decoding: u[tokens[i].range], as: UTF16.self) }
        var target = open - 1
        var invocation = "value"
        if target >= 0, word(target) == "." {
            target -= 1
        } else if target >= 1, word(target) == "value", word(target - 1) == "." {
            target -= 2
        } else { return nil }
        guard target >= 0, [.identifier, .environment].contains(tokens[target].kind) else { return nil }
        let name = word(target)
        // Scope identities are token offsets, not depths: sibling blocks must
        // never leak their locals into one another.
        var scopes: [Int] = []
        var paths: [[Int]] = []
        for i in 0..<open {
            paths.append(scopes)
            switch tokens[i].kind {
            case .openBrace, .openParen, .openBracket: scopes.append(i)
            case .closeBrace, .closeParen, .closeBracket: if !scopes.isEmpty { scopes.removeLast() }
            default: break
            }
        }
        let callScope = paths[target]
        var found: SCClassLibrary.Method?
        var bestDepth = -1
        guard target >= 2 else { return nil }
        for i in 0..<(target - 1) where tokens[i].kind == tokens[target].kind && word(i) == name {
            guard word(i + 1) == "=", i == 0 || word(i - 1) != ".",
                  i + 2 < target else { continue }
            let path = tokens[i].kind == .environment ? [] : paths[i]
            guard callScope.starts(with: path), path.count >= bestDepth else { continue }
            bestDepth = path.count
            found = nil // A later non-function assignment invalidates the hint.
            guard tokens[i + 2].kind == .openBrace,
                  let arguments = functionArguments(after: i + 2, tokens: tokens, u: u) else { continue }
            invocation = word(open - 1) == "." ? "" : "value"
            found = SCClassLibrary.Method(name: invocation, owner: name, isClassMethod: true, arguments: arguments)
        }
        return found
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

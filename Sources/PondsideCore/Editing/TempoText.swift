/// What the tempo picker writes after `\tempo` for what was typed:
/// "Allegro 4 = 132" → `"Allegro" 4 = 132`, and the same without spaces
/// ("4=120", "Allegro 4.=60", "q=96", "♩=60", "4 = 120-132"). Words alone
/// become quoted text; a metronome mark is never written as text.
public enum TempoText {
    public static func lilypond(_ typed: String) -> String {
        let text = typed.trimmingWhitespace
        guard let eq = text.lastIndex(of: "=") else { return quoted(text) }
        let rate = text[text.index(after: eq)...].trimmingWhitespace
        var head = text[..<eq].trimmingWhitespace[...]
        // The note value just before `=`: digits and dots, or a note sign.
        var dots = 0
        while head.last == "." { head.removeLast(); dots += 1 }
        var unit = ""
        while let c = head.last, c.isASCII, c.isNumber { unit.insert(c, at: unit.startIndex); head.removeLast() }
        // A letter stands for a note value only on its own ("Andante=60" is words).
        if unit.isEmpty, let c = head.last, let value = signs[c],
           !c.isLetter || head.dropLast().last.map({ $0.isWhitespace }) ?? true {
            unit = value
            head.removeLast()
            while head.last == "." { head.removeLast(); dots += 1 }
        }
        let label = String(head).trimmingWhitespace
        guard ["1", "2", "4", "8", "16", "32", "64"].contains(unit), isRate(rate) else { return quoted(text) }
        let mark = unit + String(repeating: ".", count: dots) + " = " + rate.replacing("–", with: "-")
        return label.isEmpty ? mark : quoted(label) + " " + mark
    }

    /// `q`, `h`, `e`, `w` and the note signs, for the beat's note value.
    private static let signs: [Character: String] = [
        "q": "4", "h": "2", "e": "8", "w": "1", "♩": "4", "♪": "8", "𝅗𝅥": "2", "𝅝": "1",
    ]

    /// `120`, `120-132` (or with an en dash).
    private static func isRate(_ s: String) -> Bool {
        let parts = s.replacing("–", with: "-").split(separator: "-", omittingEmptySubsequences: false)
            .map { $0.trimmingWhitespace }
        return (1...2).contains(parts.count) && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }

    private static func quoted(_ text: String) -> String {
        var out = "\""
        for c in text {
            if c == "\\" || c == "\"" { out.append("\\") }
            out.append(c)
        }
        return out + "\""
    }
}

extension StringProtocol {
    fileprivate var trimmingWhitespace: String {
        var s = Substring(self)
        while let c = s.first, c.isWhitespace { s.removeFirst() }
        while let c = s.last, c.isWhitespace { s.removeLast() }
        return String(s)
    }
}

extension String {
    fileprivate func replacing(_ a: String, with b: String) -> String {
        split(separator: Character(a), omittingEmptySubsequences: false).joined(separator: b)
    }
}

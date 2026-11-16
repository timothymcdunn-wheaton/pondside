extension LensScoreWindow {
    /// The strip as it will look with `meters` (bar number → meter) in place
    /// of those bars' own: what the lens shows the moment a meter change is
    /// asked for, until the edited source builds the real strip (or the
    /// change is refused and the old one returns). Only the time signatures
    /// change, each printed where the meter differs from the bar before, and
    /// an empty bar's whole-bar rest takes its new length; notes stay where
    /// they are. Nil when no bar shown changes.
    public func previewingMeters(_ meters: [Int: LensTime]) -> LensScoreWindow? {
        guard meters.keys.contains(where: bars.contains) else { return nil }
        let lines = xml.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var out: [String] = []
        out.reserveCapacity(lines.count + 4)
        var oldTime: LensTime?
        var newTime: LensTime?
        var changed = false
        var i = 0
        while i < lines.count {
            let line = lines[i]
            out.append(line)
            i += 1
            guard let number = Self.measureNumber(line) else { continue }
            var attributes: String?
            if i < lines.count, lines[i].hasPrefix(Self.attributesIndent + "<attributes>") {
                attributes = lines[i]
                i += 1
            }
            let first = oldTime == nil
            if let written = attributes.flatMap(Self.time(in:)) { oldTime = written }
            let meter = meters[number] ?? oldTime ?? .common
            let printed = first || meter != newTime
            newTime = meter
            let time = printed ? "<time><beats>\(meter.beats)</beats><beat-type>\(meter.beatType)</beat-type></time>" : ""
            let body = Self.replacingTime(in: attributes.map(Self.body(of:)) ?? "", with: time)
            if !body.isEmpty { out.append(Self.attributesIndent + "<attributes>\(body)</attributes>") }
            if (attributes.map(Self.body(of:)) ?? "") != body { changed = true }
            // An empty bar's rest fills the bar it stands in.
            if meters[number] != nil, i < lines.count, let rest = Self.resizingMeasureRest(lines[i], to: meter), rest != lines[i] {
                out.append(rest)
                i += 1
                changed = true
            }
        }
        guard changed else { return nil }
        var preview = self
        preview.xml = out.joined(separator: "\n")
        return preview
    }

    private static let attributesIndent = "      "

    /// The first `needle` in `text` at or after `start` (stdlib only).
    private static func find(_ needle: String, in text: String, from start: String.Index? = nil) -> Range<String.Index>? {
        var i = start ?? text.startIndex
        while i < text.endIndex {
            if text[i...].hasPrefix(needle) { return i..<text.index(i, offsetBy: needle.count) }
            i = text.index(after: i)
        }
        return nil
    }

    private static func measureNumber(_ line: String) -> Int? {
        let prefix = "    <measure number=\""
        guard line.hasPrefix(prefix) else { return nil }
        return Int(String(line.dropFirst(prefix.count).prefix { $0 != "\"" }))
    }

    private static func body(of attributes: String) -> String {
        let open = attributesIndent + "<attributes>", close = "</attributes>"
        guard attributes.hasPrefix(open), attributes.hasSuffix(close) else { return "" }
        return String(attributes.dropFirst(open.count).dropLast(close.count))
    }

    private static func time(in attributes: String) -> LensTime? {
        guard let beats = element("beats", in: attributes).flatMap(Int.init),
              let beatType = element("beat-type", in: attributes).flatMap(Int.init) else { return nil }
        return LensTime(beats: beats, beatType: beatType)
    }

    private static func element(_ name: String, in text: String) -> String? {
        guard let start = find("<\(name)>", in: text), let end = find("</\(name)>", in: text, from: start.upperBound)
        else { return nil }
        return String(text[start.upperBound..<end.lowerBound])
    }

    /// The attributes' `<time>` replaced by `time` (empty removes it), in
    /// MusicXML's order: after `<divisions>` and `<key>`, before `<clef>`.
    private static func replacingTime(in body: String, with time: String) -> String {
        var body = body
        if let start = find("<time>", in: body), let end = find("</time>", in: body, from: start.upperBound) {
            body.removeSubrange(start.lowerBound..<end.upperBound)
        }
        guard !time.isEmpty else { return body }
        if let clef = find("<clef>", in: body) { body.insert(contentsOf: time, at: clef.lowerBound) }
        else { body += time }
        return body
    }

    private static func resizingMeasureRest(_ line: String, to meter: LensTime) -> String? {
        let open = "<note><rest measure=\"yes\"/><duration>"
        guard let start = find(open, in: line), let end = find("</duration>", in: line, from: start.upperBound)
        else { return nil }
        var line = line
        line.replaceSubrange(start.upperBound..<end.lowerBound,
                             with: String(meter.wholeNotes.wholeNoteUnits(divisions: LensScoreBuilder.divisions)))
        return line
    }
}

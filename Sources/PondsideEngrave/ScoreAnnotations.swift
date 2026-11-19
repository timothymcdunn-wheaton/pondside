import Foundation
import PondsideCore
import PondsideTiming

/// Labels the canvas can show over the engraving, for working on the patch
/// (display only, never engraved or exported): each `\collection`'s index
/// on its staff (`~ec[3]`, i.e. `~collectionsOn['elecUp'][3]`), and each
/// cue's time in the mockup. Both come from the timing dump's rows, placed
/// on the glyphs those rows' source positions produced.
public struct ScoreAnnotation: Sendable, Hashable {
    public var page: Int
    /// What the label points at, in page coordinates.
    public var bounds: Rect
    public var text: String

    public init(page: Int, bounds: Rect, text: String) {
        self.page = page
        self.bounds = bounds
        self.text = text
    }
}

public enum ScoreAnnotations {
    /// `ec[i]` over each collection, `i` counting that staff's collections
    /// in score order. With collections on several staves, a staff other
    /// than `ecStaff` is named: `elecDown[2]` (`~collectionsOn['elecDown'][2]`).
    public static func collections(log: TimingLog, pages: [EngravedPage], ecStaff: String = "elecUp") -> [ScoreAnnotation] {
        var staves: [String] = []
        for r in log.rows {
            if case .collectionNote(let s, _, _) = r.kind, !staves.contains(s) { staves.append(s) }
        }
        var locator = Locator(pages)
        var out: [ScoreAnnotation] = []
        for staff in staves {
            let name = staves.count == 1 || staff == ecStaff ? "ec" : (staff.isEmpty ? "staff" : staff)
            for (i, c) in Collections.find(in: log, staff: staff).enumerated() {
                guard let (page, bounds) = locator.locate(c.origins) else { continue }
                out.append(ScoreAnnotation(page: page, bounds: bounds, text: "\(name)[\(i)]"))
            }
        }
        return out
    }

    /// Each cue's time in the mockup (`1:04.9`) over its cue box.
    public static func cueTimes(log: TimingLog, pages: [EngravedPage]) -> [ScoreAnnotation] {
        let map = TempoMap(log)
        var locator = Locator(pages)
        var out: [ScoreAnnotation] = []
        for r in log.rows {
            guard case .text(let text) = r.kind, text.hasPrefix("cue "), let origin = r.origin,
                  let (page, bounds) = locator.locate([origin]) else { continue }
            out.append(ScoreAnnotation(page: page, bounds: bounds, text: clock(map.seconds(at: r.moment))))
        }
        return out
    }

    /// `m:ss.s`, the way a performer reads a stopwatch.
    public static func clock(_ seconds: Double) -> String {
        let tenths = Int((max(0, seconds) * 10).rounded())
        let minutes = tenths / 600, rest = tenths % 600
        let s = rest / 10, t = rest % 10
        return "\(minutes):\(s < 10 ? "0" : "")\(s).\(t)"
    }

    /// Glyphs by source position, on the first page that has any.
    struct Locator {
        var pages: [EngravedPage]
        private var canonical: [String: String] = [:]

        init(_ pages: [EngravedPage]) { self.pages = pages }

        mutating func canon(_ path: String) -> String {
            if let known = canonical[path] { return known }
            let value = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
            canonical[path] = value
            return value
        }

        /// LilyPond may report a relative path in the timing and an absolute
        /// one in the SVG.
        mutating func same(_ a: String, _ b: String) -> Bool {
            if a == b { return true }
            let ca = canon(a), cb = canon(b)
            if ca == cb { return true }
            if !a.hasPrefix("/") { return cb.hasSuffix("/" + a) }
            if !b.hasPrefix("/") { return ca.hasSuffix("/" + b) }
            return false
        }

        mutating func locate(_ origins: [TimingLog.Row.Origin]) -> (Int, Rect)? {
            for (index, page) in pages.enumerated() {
                var graphics: [Graphic] = []
                for o in origins {
                    graphics += page.linkedGraphics(at: SourcePosition(line: o.line, character: o.character)).filter {
                        guard let link = $0.link else { return false }
                        return same(link.path, o.file)
                    }
                }
                if let bounds = EngravedPage.bounds(of: graphics) { return (index, bounds) }
            }
            return nil
        }
    }
}

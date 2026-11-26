import PondsideCore
import PondsideTiming

/// Engraving a score's pages in parallel, page range by page range.
///
/// LilyPond can't lay out part of a score, but it can leave part of it out:
/// with `Score.skipTypesetting` on, it still interprets the music (bar
/// numbers, clefs, timing are all right) but makes no grobs. When a score's
/// systems and pages are fixed (Pondside's structure, `breaks=1`), each page
/// starts at a known moment, so a job can typeset only its own pages and the
/// jobs can run at once. DESIGN.md §5 has the reasoning; `SessionSettings.
/// pageRange` is the LilyPond side.
///
/// A job typesets more than it keeps:
/// - from the last timestep before its first page, so whatever LilyPond
///   does at the first typeset moment (a bar line, the tempo it hadn't seen)
///   happens on a page that is thrown away;
/// - through the first moment of the next page, so the last system ends as
///   it does in the whole score;
/// - and further out, by whole pages, until no spanner (a slur, a hairpin,
///   a graphic) crosses either end: a spanner cut short is drawn wrongly or
///   not at all, and the score's own Scheme may fail on it.
public struct PageLayout: Sendable, Equatable {
    /// Each page of the engraving, in order: the moment its first system
    /// starts, or nil for a page without music (a cover, a filler).
    public var pageStarts: [Rational?]
    /// Spanners, as the moments of their left and right columns. Whole-staff
    /// ones (staff lines, the staff's own group) are left out.
    public var spans: [Span]

    public struct Span: Sendable, Equatable {
        public var from: Rational
        public var to: Rational
        public init(from: Rational, to: Rational) {
            self.from = from
            self.to = to
        }
    }

    public init(pageStarts: [Rational?], spans: [Span] = []) {
        self.pageStarts = pageStarts
        self.spans = spans
    }

    public static let marker = "PONDSIDE-LAYOUT\t"

    /// Reads the rows `SessionSettings.layoutDump` logs. Nil if the log has
    /// no page rows (the dump didn't run, or the score has no pages).
    public init?(parsing log: String) {
        var pages: [Int: Rational?] = [:]
        var spans: [Span] = []
        for line in log.split(separator: "\n") where line.hasPrefix(Self.marker) {
            let f = line.dropFirst(Self.marker.count).split(separator: "\t", omittingEmptySubsequences: false)
            switch f.first {
            case "page" where f.count >= 3:
                guard let n = Int(f[1]), n >= 1 else { continue }
                pages[n] = Rational(parsing: f[2])
            case "span" where f.count >= 3:
                if let a = Rational(parsing: f[1]), let b = Rational(parsing: f[2]), a < b {
                    spans.append(Span(from: a, to: b))
                }
            default:
                continue
            }
        }
        guard !pages.isEmpty, pages.keys.sorted() == Array(1...pages.count) else { return nil }
        self.pageStarts = (1...pages.count).map { pages[$0]! }
        self.spans = spans
    }

    /// The music's pages: one run of pages that each start later than the
    /// one before. Nil when the layout can't be split by page (no music, a
    /// page without music between music pages).
    var musicPages: ClosedRange<Int>? {
        guard let first = pageStarts.firstIndex(where: { $0 != nil }),
              let last = pageStarts.lastIndex(where: { $0 != nil }) else { return nil }
        for i in first...last {
            guard let s = pageStarts[i] else { return nil }
            if i > first, let p = pageStarts[i - 1], !(p < s) { return nil }
        }
        return first...last
    }
}

/// One LilyPond run of a page-range engraving.
public struct PageRangeJob: Sendable, Equatable {
    /// The pages kept from this run, as indices into the whole engraving.
    /// The run's own output numbers its pages the same way.
    public var keep: ClosedRange<Int>
    /// The first moment typeset; zero: from the start, with whatever comes
    /// before the music (the cover, the notes).
    public var from: Rational
    /// The last moment typeset; nil: to the end, with what follows it.
    public var to: Rational?
    /// The page number `from` falls on (1-based); the run fills the pages
    /// before it with blank ones, so every page keeps its number.
    public var firstPage: Int

    public init(keep: ClosedRange<Int>, from: Rational, to: Rational?, firstPage: Int) {
        self.keep = keep
        self.from = from
        self.to = to
        self.firstPage = firstPage
    }
}

public enum PageRanges {
    /// The jobs that engrave pages `dirtyFrom...` of `layout` (all of them
    /// when nil), at most `workers` of them. `moments`: the moments things
    /// happen at, ascending (the timing log's), for each job's first step.
    /// Nil when the layout can't be split, or one job would do it all.
    public static func plan(_ layout: PageLayout, moments: [Rational], workers: Int,
                            dirtyFrom: Int? = nil) -> [PageRangeJob]? {
        guard workers >= 1, let music = layout.musicPages else { return nil }
        let pageCount = layout.pageStarts.count
        // A changed page before the music (the cover) changes them all; one
        // after it (a closing note) is the last music page's job's.
        let first = min(max(music.lowerBound, dirtyFrom ?? 0), music.upperBound)
        // One job per page, then merge: first where it costs nothing (pages
        // that must be typeset together anyway), then the cheapest pairs
        // until there are no more jobs than workers.
        var jobs: [(keep: ClosedRange<Int>, extent: ClosedRange<Int>)] = (first...music.upperBound).map { p in
            (p...p, extent(layout, music, moments, keeping: p...p))
        }
        func merged(_ a: Int) -> (keep: ClosedRange<Int>, extent: ClosedRange<Int>) {
            let keep = jobs[a].keep.lowerBound...jobs[a + 1].keep.upperBound
            return (keep, extent(layout, music, moments, keeping: keep))
        }
        var i = 0
        while i + 1 < jobs.count {
            let m = merged(i)
            if m.extent.count <= max(jobs[i].extent.count, jobs[i + 1].extent.count) {
                jobs[i] = m
                jobs.remove(at: i + 1)
            } else {
                i += 1
            }
        }
        while jobs.count > workers {
            let best = (0..<(jobs.count - 1)).min { merged($0).extent.count < merged($1).extent.count }!
            jobs[best] = merged(best)
            jobs.remove(at: best + 1)
        }
        let planned = jobs.map { j in
            var out = job(layout, music, moments, keeping: j.keep, pageCount: pageCount)
            // The first music page's job also brings the pages before the
            // music, and the last one those after it.
            if j.keep.lowerBound == music.lowerBound, (dirtyFrom ?? 0) <= music.lowerBound {
                out.keep = 0...out.keep.upperBound
            }
            if j.keep.upperBound == music.upperBound { out.keep = out.keep.lowerBound...(pageCount - 1) }
            return out
        }
        // One job typesetting everything is a full compile.
        if planned.count == 1, planned[0].from == .zero, planned[0].to == nil { return nil }
        return planned
    }

    /// The pages a job keeping `keep` must typeset: see `PageLayout`.
    static func extent(_ layout: PageLayout, _ music: ClosedRange<Int>, _ moments: [Rational],
                       keeping keep: ClosedRange<Int>) -> ClosedRange<Int> {
        var t0 = keep.lowerBound, t1 = keep.upperBound
        while true {
            let (from, to) = bounds(layout, music, moments, t0, t1)
            var n0 = t0, n1 = t1
            for s in layout.spans {
                if s.from < from && from < s.to { n0 = min(n0, page(layout, music, containing: s.from)) }
                if let to, s.from < to && to < s.to { n1 = max(n1, page(layout, music, before: s.to)) }
            }
            if from == .zero { n0 = music.lowerBound }
            if n0 == t0 && n1 == t1 { return t0...t1 }
            t0 = n0
            t1 = n1
        }
    }

    private static func job(_ layout: PageLayout, _ music: ClosedRange<Int>, _ moments: [Rational],
                            keeping keep: ClosedRange<Int>, pageCount: Int) -> PageRangeJob {
        let e = extent(layout, music, moments, keeping: keep)
        let (from, to) = bounds(layout, music, moments, e.lowerBound, e.upperBound)
        // `from` is on the page before the extent's first (the step before it).
        return PageRangeJob(keep: keep, from: from, to: to, firstPage: from == .zero ? 1 : e.lowerBound)
    }

    /// What a job typesetting pages t0...t1 typesets: from the last moment
    /// before t0's first (zero at the start), through t1's next page's first.
    private static func bounds(_ layout: PageLayout, _ music: ClosedRange<Int>, _ moments: [Rational],
                               _ t0: Int, _ t1: Int) -> (Rational, Rational?) {
        let start = layout.pageStarts[t0]!
        var from = Rational.zero
        if t0 > music.lowerBound, let before = last(in: moments, before: start) {
            // The latest step on the page before that no spanner crosses, if
            // there is one: a spanner ending where the page starts (a hairpin
            // to the barline) then needn't take in the page before.
            from = before
            let floor = layout.pageStarts[t0 - 1]!
            var i = index(in: moments, before: start)
            while i >= 0, !(moments[i] < floor) {
                let m = moments[i]
                if !layout.spans.contains(where: { $0.from < m && m < $0.to }) { from = m; break }
                i -= 1
            }
        }
        let to = t1 < music.upperBound ? layout.pageStarts[t1 + 1]! : nil
        return (from, to)
    }

    private static func last(in sorted: [Rational], before m: Rational) -> Rational? {
        let i = index(in: sorted, before: m)
        return i >= 0 ? sorted[i] : nil
    }

    /// The index of the last element below `m` (-1: none).
    private static func index(in sorted: [Rational], before m: Rational) -> Int {
        var lo = 0, hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid] < m { lo = mid + 1 } else { hi = mid }
        }
        return lo - 1
    }

    /// The music page a moment falls on.
    private static func page(_ layout: PageLayout, _ music: ClosedRange<Int>, containing m: Rational) -> Int {
        var p = music.lowerBound
        while p < music.upperBound, let next = layout.pageStarts[p + 1], !(m < next) { p += 1 }
        return p
    }

    /// The music page of the moment just before `m`: a spanner that ends
    /// where a page starts ends on the page before it.
    private static func page(_ layout: PageLayout, _ music: ClosedRange<Int>, before m: Rational) -> Int {
        var p = music.lowerBound
        while p < music.upperBound, let next = layout.pageStarts[p + 1], next < m { p += 1 }
        return p
    }

    /// Whether a job's run laid its pages out where the plan expects: each
    /// kept page, and the one after them, starts at the same moment as in
    /// `layout`. An edit that moved a page break fails this.
    public static func matches(_ job: PageRangeJob, output: PageLayout, expected layout: PageLayout) -> Bool {
        let last = min(job.keep.upperBound + 1, layout.pageStarts.count - 1)
        guard output.pageStarts.count > last else { return false }
        for p in job.keep.lowerBound...last where output.pageStarts[p] != layout.pageStarts[p] {
            return false
        }
        return true
    }

    /// The first page an edit can change, or nil if it can't be told (the
    /// whole score must be redone). `old`/`new`: the edited file's text as
    /// the pages were engraved and as it is now. `links`: where each page's
    /// links into that file point.
    ///
    /// Pages are fixed, and music only reaches forward (a clef changes what
    /// follows it), so pages before the first one the edited music is on keep.
    /// The edited music lies between the linked positions just before and
    /// just after the change; the first page either is on is the answer (at
    /// the end of a file, the one before). An edit with nothing linked
    /// before it (a definition at the top of a file, a file without music)
    /// changes everything. A definition between two pieces of music can be
    /// used anywhere after it, and is missed: the full compile that checks
    /// a page-range engraving puts that right.
    public static func firstChangedPage(old: String, new: String, links: [[SourcePosition]]) -> Int? {
        guard old != new, let change = changedPositions(old: old, new: new) else { return nil }
        var before: SourcePosition?
        var after: SourcePosition?
        for page in links {
            for p in page {
                if p < change.lowerBound, before.map({ p > $0 }) ?? true { before = p }
                if p >= change.upperBound, after.map({ p < $0 }) ?? true { after = p }
            }
        }
        guard let before else { return nil }
        return links.firstIndex { $0.contains(before) || after.map($0.contains) == true }
    }

    /// The changed span of `old` (common prefix and suffix removed), as
    /// positions in `old`.
    static func changedPositions(old: String, new: String) -> ClosedRange<SourcePosition>? {
        let a = Array(old.unicodeScalars), b = Array(new.unicodeScalars)
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < a.count - prefix, suffix < b.count - prefix,
              a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        func position(_ offset: Int) -> SourcePosition {
            var line = 1, character = 0
            for s in a[0..<offset] {
                if s == "\n" { line += 1; character = 0 } else { character += 1 }
            }
            return SourcePosition(line: line, character: character)
        }
        return position(prefix)...position(a.count - suffix)
    }
}

extension EngravedPage {
    /// The page with its links moved by `move` (pages kept from an earlier
    /// engraving, their links brought up to the text as it is now). A link
    /// `move` returns nil for is dropped.
    public func movingLinks(_ move: (PointAndClickLocation) -> PointAndClickLocation?) -> EngravedPage {
        var page = EngravedPage(widthMM: widthMM, heightMM: heightMM, viewBox: viewBox,
                                graphics: graphics.map { g in
                                    var g = g
                                    if let link = g.link { g.link = move(link) }
                                    return g
                                },
                                unsupportedElements: unsupportedElements)
        page.markers = markers
        return page
    }
}

/// Whether two engravings of a page draw the same thing. LilyPond writes a
/// page's elements in the order it made their grobs, which a page-range run
/// changes, and its last digit can differ by one; neither shows. Where
/// links point is not compared: a page kept across an edit links to the
/// text it was engraved from (`LinkMover` moves them in the app).
public enum PageEquivalence {
    public static func same(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        if a == b { return true }
        let x = elements(withoutLinkTargets(a)), y = elements(withoutLinkTargets(b))
        guard x.count == y.count else { return false }
        for (p, q) in zip(x, y) {
            guard p.template == q.template, p.numbers.count == q.numbers.count else { return false }
            for (m, n) in zip(p.numbers, q.numbers) where abs(m - n) > 0.00051 { return false }
        }
        return true
    }

    private struct Element: Comparable {
        var template: [UInt8]
        var numbers: [Double]
        static func < (l: Element, r: Element) -> Bool {
            if l.template != r.template { return l.template.lexicographicallyPrecedes(r.template) }
            // Rounded, so the last digit doesn't reorder twins.
            return l.numbers.map { ($0 * 100).rounded() }.lexicographicallyPrecedes(r.numbers.map { ($0 * 100).rounded() })
        }
    }

    /// The bytes with each `textedit://…` up to its closing quote removed.
    static func withoutLinkTargets(_ bytes: [UInt8]) -> [UInt8] {
        let needle = Array("textedit://".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == needle[0], i + needle.count <= bytes.count, Array(bytes[i..<(i + needle.count)]) == needle {
                while i < bytes.count, bytes[i] != UInt8(ascii: "\"") { i += 1 }
                continue
            }
            out.append(bytes[i])
            i += 1
        }
        return out
    }

    /// Each element (from one `<` to the next), its numbers taken out.
    private static func elements(_ bytes: [UInt8]) -> [Element] {
        var out: [Element] = []
        var template: [UInt8] = []
        var numbers: [Double] = []
        var i = 0
        func flush() {
            if !template.isEmpty || !numbers.isEmpty { out.append(Element(template: template, numbers: numbers)) }
            template = []
            numbers = []
        }
        while i < bytes.count {
            let c = bytes[i]
            if c == UInt8(ascii: "<") { flush() }
            let startsNumber = (c >= 48 && c <= 57)
                || (c == UInt8(ascii: "-") && i + 1 < bytes.count && bytes[i + 1] >= 48 && bytes[i + 1] <= 57)
            if startsNumber {
                var j = i + 1
                while j < bytes.count, (bytes[j] >= 48 && bytes[j] <= 57) || bytes[j] == UInt8(ascii: ".") { j += 1 }
                if let v = Double(String(decoding: bytes[i..<j], as: UTF8.self)) {
                    numbers.append(v)
                    template.append(0)
                    i = j
                    continue
                }
            }
            template.append(c)
            i += 1
        }
        flush()
        return out.sorted()
    }
}

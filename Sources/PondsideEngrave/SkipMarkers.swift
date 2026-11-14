import PondsideCore

/// Skips (`s4`, `s1*0`) on the canvas. LilyPond draws nothing for a skip,
/// and anything it drew would take part in spacing (a moment only skips
/// reach would gain a column), so the canvas places them itself: one
/// marker per skip, at its onset on its voice's staff, in the skip-marker
/// colour and linked to its `s`. Like hidden notation (`HiddenGraphics`)
/// it shows only under the pointer and when selected, and a click selects
/// it, though anything visible under the pointer wins.
///
/// The staff is found from the voice's engraved neighbours: the staff they
/// sit on in that system, or, where the voice shows nothing there, its
/// usual staff of the system. A voice the engraving never shows, and a
/// skip whose moment isn't known, gets no marker.
public enum SkipMarkers {
    /// The marker's width, and the step between markers sharing an onset
    /// on one staff, in staff spaces.
    static let width = 1.2
    static let step = 1.4

    /// `pages` with each skip's marker added. `trees` are the score's
    /// files as engraved, the root first; `map` was built from them.
    public static func adding(to pages: [EngravedPage], trees: [SyntaxTree], map: MomentMap,
                              fileIndex: (String) -> Int?) -> [EngravedPage] {
        let markers = self.markers(pages: pages, trees: trees, map: map, fileIndex: fileIndex)
        guard !markers.allSatisfy(\.isEmpty) else { return pages }
        return zip(pages, markers).map { page, added in
            guard !added.isEmpty else { return page }
            var out = EngravedPage(widthMM: page.widthMM, heightMM: page.heightMM, viewBox: page.viewBox,
                                   graphics: page.graphics + added, unsupportedElements: page.unsupportedElements)
            out.markers = page.markers
            return out
        }
    }

    /// The markers of each page.
    public static func markers(pages: [EngravedPage], trees: [SyntaxTree], map: MomentMap,
                               fileIndex: (String) -> Int?) -> [[Graphic]] {
        var out = Array(repeating: [Graphic](), count: pages.count)
        let staves = pages.map(\.staves)
        guard let space = staves.lazy.compactMap({ $0.first?.space }).first, space > 0 else { return out }

        // Every linked graphic by file and position, and the path each
        // file's links spell (a marker's link must match the others').
        var linked: [Int: [SourcePosition: [(page: Int, bounds: Rect)]]] = [:]
        var paths: [Int: String] = [:]
        var known: [String: Int?] = [:]
        for (p, page) in pages.enumerated() {
            for g in page.graphics {
                guard let link = g.link else { continue }
                let f: Int?
                if let k = known[link.path] { f = k } else { f = fileIndex(link.path); known[link.path] = f }
                guard let f, trees.indices.contains(f) else { continue }
                if paths[f] == nil { paths[f] = link.path }
                linked[f, default: [:]][link.position, default: []].append((p, g.bounds))
            }
        }

        /// The staves of system `s`, top to bottom.
        func systemStaves(_ s: Int) -> [Staff] {
            let system = map.systems[s]
            return staves[system.page].filter { system.top <= $0.top && $0.bottom <= system.bottom }.sorted { $0.top < $1.top }
        }
        func system(page: Int, y: Double) -> Int? {
            map.systems.indices.first { map.systems[$0].page == page && map.systems[$0].top <= y && y <= map.systems[$0].bottom }
        }

        var moments = VoiceMoments(trees: trees)
        // Markers so far, by system, staff top and onset: a second skip at
        // the same place stands beside the first.
        var taken: [String: Int] = [:]

        for (f, tree) in trees.enumerated() {
            guard let path = paths[f], let positions = linked[f] else { continue }
            let source = SourceText(tree.text)
            func position(_ offset: Int) -> SourcePosition {
                source.position(of: tree.text.utf8.index(tree.text.startIndex, offsetBy: offset))
            }
            // The file's engraved positions as offsets, in order.
            let engraved: [(offset: Int, hits: [(page: Int, bounds: Rect)])] = positions.compactMap { p, hits in
                source.index(of: p).map { (tree.text.utf8.distance(from: tree.text.startIndex, to: $0), hits) }
            }.sorted { $0.offset < $1.offset }
            let skipStarts = Set(tree.events.filter { $0.kind == .spacer }.map(\.range.lowerBound))
            // Events by voice (the lens's block: a staff's music, or one
            // voice of a split).
            var voices: [Range<Int>: [Int]] = [:]
            var order: [LensBlock] = []
            for e in tree.events.indices where tree.events[e].kind != .lyric {
                guard let block = LensBlockFinder.block(in: tree, at: tree.events[e].range.lowerBound) else { continue }
                if voices[block.range] == nil { order.append(block) }
                voices[block.range, default: []].append(e)
            }
            for block in order {
                let key = block.range
                let events = voices[key]!
                let skips = events.filter { tree.events[$0].kind == .spacer && tree.collection(containingEvent: $0) == nil }
                guard !skips.isEmpty else { continue }
                // Where the voice's music is engraved: its notes, and the
                // marks and graphics its skips carry. Per system, the staff
                // (or, on a hidden staff, the band) they occupy.
                var shown: [Int: [Rect]] = [:]
                let lo = engraved.partitionIndex { $0.offset >= key.lowerBound }
                for entry in engraved[lo...].prefix(while: { $0.offset < key.upperBound }) where !skipStarts.contains(entry.offset) {
                    for hit in entry.hits {
                        guard let s = system(page: hit.page, y: hit.bounds.midY) else { continue }
                        shown[s, default: []].append(hit.bounds)
                    }
                }
                guard !shown.isEmpty else { continue }
                var bands: [Int: (top: Double, bottom: Double)] = [:]
                var ordinals: [Int: Int] = [:]
                for (s, rects) in shown {
                    let here = systemStaves(s)
                    var votes: [Int: Int] = [:]
                    for r in rects {
                        let mid = Point(r.midX, r.midY)
                        let near = here.indices.filter { here[$0].band(ledgerSpaces: 8).contains(mid) }
                        if let i = near.min(by: { abs(here[$0].y(ofPosition: 4) - mid.y) < abs(here[$1].y(ofPosition: 4) - mid.y) }) {
                            votes[i, default: 0] += 1
                        }
                    }
                    if let best = votes.max(by: { ($0.value, -$0.key) < ($1.value, -$1.key) })?.key {
                        bands[s] = (here[best].top, here[best].bottom)
                        ordinals[best, default: 0] += 1
                    } else if !rects.isEmpty {
                        // No staff lines found under it (a staff drawn by a
                        // graphic, or stopped): a staff's height about the
                        // middle of what the voice shows there.
                        let mids = rects.map(\.midY).sorted()
                        let mid = mids[mids.count / 2]
                        bands[s] = (mid - 2 * space, mid + 2 * space)
                    }
                }
                let usual = ordinals.max { ($0.value, -$0.key) < ($1.value, -$1.key) }?.key

                // Onsets: the score's moments where they are one sequence;
                // in a voice split, the block's own timeline, set where the
                // block starts (by an event both know, else the score's start).
                var local: [Int: (onset: LensFraction, duration: LensFraction)]?
                var base: LensFraction?
                func onset(_ e: Int) -> LensFraction? {
                    if let known = moments.event(file: f, index: e) { return known.onset }
                    if local == nil { local = LensScoreBuilder.eventTimes(tree: tree, block: block, structure: trees.first) }
                    guard let here = local?[e] else { return nil }
                    if base == nil {
                        base = events.lazy.compactMap { i in
                            moments.event(file: f, index: i).flatMap { m in local?[i].map { m.onset - $0.onset } }
                        }.first ?? .zero
                    }
                    return here.onset + base!
                }

                for e in skips {
                    let at = position(tree.events[e].range.lowerBound)
                    // Already drawn by something (a skip carrying marks in Dynamics).
                    guard positions[at] == nil, let onset = onset(e), let (s, x) = map.place(onset) else { continue }
                    let band: (top: Double, bottom: Double)
                    if let b = bands[s] {
                        band = b
                    } else if let usual, case let here = systemStaves(s), here.indices.contains(usual) {
                        band = (here[usual].top, here[usual].bottom)
                    } else { continue }
                    let key = "\(s):\(Int((band.top * 100).rounded())):\(onset)"
                    let k = taken[key, default: 0]
                    taken[key] = k + 1
                    let left = x - 0.2 * space + Double(k) * step * space
                    let bounds = Rect(x: left, y: band.top - 0.5 * space, width: width * space,
                                      height: band.bottom - band.top + space)
                    let line = left + 0.2 * space
                    let hairline = VectorPath([.move(Point(line, band.top)), .line(Point(line, band.bottom))])
                    let link = PointAndClickLocation(path: path, line: at.line, character: at.character, column: at.character + 1)
                    out[map.systems[s].page].append(Graphic(
                        content: .path(hairline, fill: nil, stroke: .skipMarker, style: StrokeStyle(width: 0.12 * space, dash: [0.3 * space, 0.25 * space])),
                        bounds: bounds, link: link))
                }
            }
        }
        return out
    }
}

fileprivate extension Array {
    /// The first index whose element satisfies `isAfter`, which must be
    /// false and then true along the array.
    func partitionIndex(_ isAfter: (Element) -> Bool) -> Int {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if isAfter(self[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }
}

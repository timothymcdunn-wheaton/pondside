/// Which part of an engraving `page_image` shows: a marked section's systems
/// (the marked width, widened for context, and the whole system's height),
/// one system of a page, or a whole page. Rects are in page (viewBox) units.
public enum PageImageRegion {
    public struct Crop: Sendable, Equatable {
        /// 0-based page index.
        public let page: Int
        /// 0-based system on that page, when the crop is one system.
        public let system: Int?
        public let rect: Rect
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case noPage(Int, count: Int)
        case noSystem(Int, page: Int, count: Int)

        public var description: String {
            switch self {
            case let .noPage(p, count): return "page \(p + 1) doesn't exist (the score has \(count))"
            case let .noSystem(s, page, count): return "page \(page + 1) has no system \(s + 1) (it has \(count))"
            }
        }
    }

    /// Room around a crop, in staff spaces.
    static let marginSpaces = 3.0
    /// How far a marked range is widened on each side, in staff spaces.
    static let contextSpaces = 12.0

    /// One crop per system of the marked section.
    public static func crops(section: GraphicSection, pages: [EngravedPage]) -> [Crop] {
        section.systems.compactMap { s in
            guard pages.indices.contains(s.page) else { return nil }
            let page = pages[s.page]
            let space = s.staff.space > 0 ? s.staff.space : 1
            let bands = page.systems
            let index = bands.firstIndex { $0.overlaps(s.system) }
            let x = (s.pageX.lowerBound - contextSpaces * space)...(s.pageX.upperBound + contextSpaces * space)
            let y = (s.system.lowerBound - marginSpaces * space)...(s.system.upperBound + marginSpaces * space)
            return Crop(page: s.page, system: index, rect: clamp(x: x, y: y, to: page.viewBox))
        }
    }

    /// One system (0-based) across the page's width, or the whole page.
    public static func crop(page index: Int, system: Int?, pages: [EngravedPage]) throws -> Crop {
        guard pages.indices.contains(index) else { throw Failure.noPage(index, count: pages.count) }
        let page = pages[index]
        guard let system else { return Crop(page: index, system: nil, rect: page.viewBox) }
        let bands = page.systems
        guard bands.indices.contains(system) else { throw Failure.noSystem(system, page: index, count: bands.count) }
        let band = bands[system]
        let space = page.staves.first.map { $0.space > 0 ? $0.space : 1 } ?? 1
        // Halfway to the neighbouring systems, so text between them shows.
        let top = system == 0 ? band.lowerBound - marginSpaces * space
            : (bands[system - 1].upperBound + band.lowerBound) / 2
        let bottom = system + 1 == bands.count ? band.upperBound + marginSpaces * space
            : (band.upperBound + bands[system + 1].lowerBound) / 2
        let x = page.viewBox.x...(page.viewBox.x + page.viewBox.width)
        return Crop(page: index, system: system, rect: clamp(x: x, y: top...bottom, to: page.viewBox))
    }

    /// Pixels per page unit for `dpi`, lowered so the longer edge stays
    /// within `maxPixels`.
    public static func scale(for rect: Rect, page: EngravedPage, dpi: Double, maxPixels: Double) -> Double {
        let unitsPerMM = page.viewBox.width > 0 && page.widthMM > 0 ? page.viewBox.width / page.widthMM : 1
        let wanted = dpi / 25.4 / unitsPerMM
        let longest = max(rect.width, rect.height)
        guard longest > 0 else { return wanted }
        return min(wanted, maxPixels / longest)
    }

    private static func clamp(x: ClosedRange<Double>, y: ClosedRange<Double>, to box: Rect) -> Rect {
        let minX = max(x.lowerBound, box.x), maxX = min(x.upperBound, box.x + box.width)
        let minY = max(y.lowerBound, box.y), maxY = min(y.upperBound, box.y + box.height)
        return Rect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }
}

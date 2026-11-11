/// Source-order navigation through compiler errors, including included files.
public enum DiagnosticNavigation {
    public struct Location: Equatable, Comparable, Sendable {
        public var file: Int
        public var offset: Int

        public init(file: Int, offset: Int) {
            self.file = file
            self.offset = offset
        }

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.file == rhs.file ? lhs.offset < rhs.offset : lhs.file < rhs.file
        }
    }

    /// Locations must be sorted in source order. Moves strictly past the
    /// caret, wrapping once through the whole project in either direction.
    public static func target(in locations: [Location], from caret: Location, backwards: Bool = false) -> Int? {
        guard !locations.isEmpty else { return nil }
        if backwards {
            return locations.lastIndex(where: { $0 < caret }) ?? locations.indices.last
        }
        return locations.firstIndex(where: { $0 > caret }) ?? locations.indices.first
    }
}

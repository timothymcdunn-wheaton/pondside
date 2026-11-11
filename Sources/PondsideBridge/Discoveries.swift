import Foundation

/// What the agents found out and want to remember: gotchas, syntax that
/// works (or silently doesn't), how a tool really behaves. Two Markdown
/// files of the same format, both the agents' and the composer's to edit:
///
/// - the project's, `pondside-discoveries.md` beside the score: this
///   piece's quirks. Small, so each agent's context carries its entries
///   (the ones for its role, and those for any).
/// - the global one, `~/Library/Application Support/Pondside/Discoveries.md`:
///   what holds for LilyPond, SuperCollider and Pondside everywhere. It
///   grows, so the context only points to it; `discovery_search` reads it,
///   and a request's own words pull in the few entries that match best.
///
/// An entry is a `## ` heading (its title), a `role: … · tags: … · date`
/// line, then the text (symptom, cause, fix). Writing the same title
/// again replaces the entry.
public enum Discoveries {
    public struct Entry: Sendable, Hashable {
        public var title: String
        /// "graphics", "patch" or "any" (the MCP roles).
        public var role: String
        public var tags: [String]
        public var date: String
        public var text: String

        public init(title: String, role: String = "any", tags: [String] = [], date: String = "", text: String) {
            self.title = title
            self.role = role
            self.tags = tags
            self.date = date
            self.text = text
        }

        func applies(to role: String?) -> Bool {
            guard let role else { return true }
            return self.role == "any" || self.role == role
        }

        public var markdown: String {
            var meta = ["role: \(role)"]
            if !tags.isEmpty { meta.append("tags: " + tags.joined(separator: ", ")) }
            if !date.isEmpty { meta.append(date) }
            return "## \(title)\n" + meta.joined(separator: " · ") + "\n\n" + text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        }
    }

    public enum Scope: String, Sendable { case project, global }

    public static let projectFileName = "pondside-discoveries.md"

    /// The project's file, in the score's folder.
    public static func projectURL(folder: URL) -> URL {
        folder.appendingPathComponent(projectFileName)
    }

    /// The global file; `PONDSIDE_DISCOVERIES` moves it (tests).
    public static var globalURL: URL {
        if let path = ProcessInfo.processInfo.environment["PONDSIDE_DISCOVERIES"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("Pondside/Discoveries.md")
    }

    /// The global file, made with its preamble if there is none yet.
    @discardableResult
    public static func ensureGlobal() throws -> URL {
        let url = globalURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(header(.global).utf8).write(to: url, options: .atomic)
        }
        return url
    }

    static func header(_ scope: Scope) -> String {
        switch scope {
        case .project:
            return "# Discoveries: this score\n\nWhat Pondside's agents found out about this piece's files (gotchas, what works). "
                + "The agents add entries with discovery_note and read them with every request; edit or delete freely.\n"
        case .global:
            return "# Pondside discoveries\n\nWhat Pondside's agents found out about LilyPond, SuperCollider and Pondside, true in any score. "
                + "The agents add entries with discovery_note and look them up with discovery_search; edit or delete freely.\n"
        }
    }

    // MARK: Reading and writing

    public static func parse(_ text: String) -> [Entry] {
        var entries: [Entry] = []
        var current: Entry?
        var body: [Substring] = []
        func flush() {
            guard var e = current else { return }
            e.text = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            entries.append(e)
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("## ") {
                flush()
                current = Entry(title: line.dropFirst(3).trimmingCharacters(in: .whitespaces), text: "")
                body = []
            } else if current != nil {
                if body.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }), line.hasPrefix("role:") {
                    for part in line.components(separatedBy: " · ") {
                        let p = part.trimmingCharacters(in: .whitespaces)
                        if p.hasPrefix("role:") { current?.role = p.dropFirst(5).trimmingCharacters(in: .whitespaces) }
                        else if p.hasPrefix("tags:") {
                            current?.tags = p.dropFirst(5).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        } else { current?.date = p }
                    }
                } else {
                    body.append(line)
                }
            }
        }
        flush()
        return entries
    }

    public static func load(_ url: URL) -> [Entry] {
        (try? String(contentsOf: url, encoding: .utf8)).map(parse) ?? []
    }

    public struct WriteResult: Sendable {
        public var replaced: Bool
        public var removed: Bool
        /// Other entries close to the new one: merge them rather than keep both.
        public var similar: [String]
    }

    /// Adds the entry, or replaces the one with its title (case aside);
    /// empty text removes it. The file keeps its own preamble and any
    /// text the composer wrote outside entries.
    @discardableResult
    public static func write(_ entry: Entry, to url: URL, scope: Scope) throws -> WriteResult {
        let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !title.contains("\n") else { throw DiscoveryError("a discovery needs a one-line title") }
        var e = entry
        e.title = title
        if e.date.isEmpty { e.date = today() }
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? header(scope)
        // The preamble is everything before the first entry.
        let lines = old.components(separatedBy: "\n")
        let first = lines.firstIndex { $0.hasPrefix("## ") } ?? lines.count
        let preamble = lines[..<first].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        var entries = parse(old)
        let key = title.lowercased()
        let index = entries.firstIndex { $0.title.lowercased() == key }
        let removing = e.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var similar: [String] = []
        if let index {
            if removing { entries.remove(at: index) } else { entries[index] = e }
        } else if !removing {
            similar = search(entries, query: title + " " + e.tags.joined(separator: " "), limit: 3)
                .filter { $0.score >= 3 }.map(\.entry.title)
            entries.append(e)
        }
        let text = (preamble.isEmpty ? header(scope).trimmingCharacters(in: .whitespacesAndNewlines) : preamble)
            + "\n\n" + entries.map(\.markdown).joined(separator: "\n")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
        return WriteResult(replaced: index != nil && !removing, removed: index != nil && removing, similar: similar)
    }

    struct DiscoveryError: Error, CustomStringConvertible {
        var description: String
        init(_ d: String) { description = d }
    }

    static func today() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    // MARK: Search

    public struct Hit: Sendable {
        public var entry: Entry
        public var score: Int
    }

    static let stopWords: Set<String> = ["the", "a", "an", "and", "or", "of", "to", "in", "on", "at", "for", "is", "it",
                                         "this", "that", "with", "from", "by", "be", "as", "make", "more", "less", "here"]

    static func words(_ s: String) -> [String] {
        s.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "\\" || $0 == ":") }
            .map(String.init).filter { $0.count > 1 && !stopWords.contains($0) }
    }

    /// Entries for the query's words, best first: a word in the title
    /// counts 3, in the tags 2, in the text 1 (prefixes count, so "stencil"
    /// finds "stencils").
    public static func search(_ entries: [Entry], query: String, role: String? = nil, limit: Int = 5) -> [Hit] {
        let q = Set(words(query))
        guard !q.isEmpty else { return [] }
        func matches(_ w: String, _ in_: [String]) -> Bool {
            in_.contains { $0 == w || ($0.hasPrefix(w) && w.count >= 4) || (w.hasPrefix($0) && $0.count >= 4) }
        }
        let hits = entries.filter { $0.applies(to: role) }.compactMap { e -> Hit? in
            let title = words(e.title), tags = e.tags.flatMap(words), text = words(e.text)
            let score = q.reduce(0) { s, w in
                s + (matches(w, title) ? 3 : 0) + (matches(w, tags) ? 2 : 0) + (matches(w, text) ? 1 : 0)
            }
            return score > 0 ? Hit(entry: e, score: score) : nil
        }
        return Array(hits.sorted { $0.score > $1.score }.prefix(max(1, limit)))
    }

    // MARK: What the agents are given

    /// The project's entries carried in full up to this many characters;
    /// past it, the newest in full and the rest by title.
    static let projectBudget = 6000

    /// For `score_context` / `patch_context`: the project's entries for the
    /// role (none yet: an empty list), and a pointer to the global file.
    public static func context(folder: URL?, role: String) -> JSONValue {
        var out: [String: JSONValue] = [:]
        if let folder {
            let url = projectURL(folder: folder)
            let entries = load(url).filter { $0.applies(to: role) }
            var used = 0
            var full: [JSONValue] = [], titles: [JSONValue] = []
            for e in entries.reversed() {
                let md = e.markdown
                if used + md.count <= projectBudget { full.append(.string(md)); used += md.count }
                else { titles.append(.string(e.title)) }
            }
            var project: [String: JSONValue] = ["file": .string(url.path), "entries": .array(full.reversed())]
            if !titles.isEmpty { project["more"] = .array(titles.reversed()) }
            out["project"] = .object(project)
        }
        let global = load(globalURL)
        var tagCounts: [String: Int] = [:]
        for e in global where e.applies(to: role) { for t in e.tags { tagCounts[t.lowercased(), default: 0] += 1 } }
        let tags = tagCounts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(20).map { JSONValue.string($0.key) }
        out["global"] = ["file": .string(globalURL.path),
                         "entries": .number(Double(global.filter { $0.applies(to: role) }.count)),
                         "tags": .array(tags)]
        out["how"] = .string(howTo)
        return .object(out)
    }

    static let howTo = "Read the project's entries before you start. Before debugging an error or trying unfamiliar syntax, discovery_search the global file. When you work out something non-obvious that cost you a retry (a gotcha, syntax that works, how a tool behaves), discovery_note it once it is verified: scope project for this score's quirks, global for what holds in any score."

    /// For a request's prompt: the global entries its words match best,
    /// in full, so a known gotcha arrives before the agent repeats it.
    public static func relevant(to request: String, role: String, limit: Int = 3, budget: Int = 2500) -> String {
        let hits = search(load(globalURL), query: request, role: role, limit: limit).filter { $0.score >= 3 }
        guard !hits.isEmpty else { return "" }
        var used = 0
        var parts: [String] = []
        for h in hits {
            let md = h.entry.markdown
            guard used + md.count <= budget else { break }
            parts.append(md)
            used += md.count
        }
        return parts.isEmpty ? "" : "Discoveries (global) that may apply:\n\n" + parts.joined(separator: "\n")
    }
}

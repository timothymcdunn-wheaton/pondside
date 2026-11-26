import Foundation
import PondsideCore

/// Runs a page-range engraving (`PageRanges`) on several warm LilyPonds.
public struct PageRangeEngraving: Sendable {
    /// The pages the jobs kept, by index in the whole engraving.
    public var pages: [Int: Data]
    /// One result for the whole: the kept pages' files, the first job's log
    /// and timing (every job
    /// interprets all of the music), every job's diagnostics, the slowest
    /// job's time.
    public var result: EngraveResult

    /// Messages a range run gives that the whole score doesn't: events at
    /// moments it didn't typeset, spanners cut at its ends. The whole score's
    /// own are back with the next full compile.
    static let rangeArtifacts = ["discarding event", "conflict with event", "unterminated", "cannot end"]

    /// Engraves `jobs`, job i on daemon i (there must be enough). Nil if any
    /// run failed or laid its pages out other than `layout` says (an edit
    /// moved a page break): the caller compiles the whole score instead.
    public static func run(_ jobs: [PageRangeJob], source: URL, layout: PageLayout,
                           daemons: [LilyPondDaemon], outputDirectory: URL) async -> PageRangeEngraving? {
        guard !jobs.isEmpty, daemons.count >= jobs.count else { return nil }
        let clock = ContinuousClock()
        let start = clock.now
        let results = await withTaskGroup(of: (Int, EngraveResult?).self) { group in
            for (i, job) in jobs.enumerated() {
                let daemon = daemons[i]
                let folder = outputDirectory.appendingPathComponent("range-\(i)", isDirectory: true)
                group.addTask {
                    let r = try? await daemon.engrave(source, outputDirectory: folder,
                                                      extraSettings: TimingDump.listener + SessionSettings.layoutDump
                                                          + SessionSettings.pageRange(job))
                    return (i, r)
                }
            }
            var out = [EngraveResult?](repeating: nil, count: jobs.count)
            for await (i, r) in group { out[i] = r }
            return out
        }
        guard !Task.isCancelled else { return nil }
        var pages: [Int: Data] = [:]
        var files: [(Int, URL)] = []
        var diagnostics: [Diagnostic] = []
        var seen = Set<Diagnostic>()
        for (job, r) in zip(jobs, results) {
            guard let r, r.succeeded, let out = r.layout,
                  PageRanges.matches(job, output: out, expected: layout) else { return nil }
            for p in job.keep {
                guard p < r.outputFiles.count, let data = try? Data(contentsOf: r.outputFiles[p]) else { return nil }
                pages[p] = data
                files.append((p, r.outputFiles[p]))
            }
            for d in r.diagnostics where d.severity != .programmingError
                && !rangeArtifacts.contains(where: { d.message.hasPrefix($0) }) && seen.insert(d).inserted {
                diagnostics.append(d)
            }
        }
        let first = results[0]!
        let result = EngraveResult(outputFiles: files.sorted { $0.0 < $1.0 }.map(\.1), diagnostics: diagnostics, log: first.log,
                                   exitStatus: 0, duration: clock.now - start)
        return PageRangeEngraving(pages: pages, result: result)
    }
}

/// Brings the links of pages kept from an earlier engraving up to the text
/// as it is now, so they read like the newly engraved pages' (whose links
/// refer to the new text). A link into a changed file moves with the text
/// around it; one in text that was replaced lands after the new text.
public struct LinkMover: Sendable {
    struct File: Sendable {
        var path: String
        var old: SourceText
        var new: SourceText
        var map: EngravingMap
    }
    let files: [File]

    /// `changes`: each changed file's path with its text as the kept pages
    /// were engraved and as it is now.
    public init(changes: [(path: String, old: String, new: String)]) {
        files = changes.filter { $0.old != $0.new }.map {
            File(path: Self.resolved($0.path), old: SourceText($0.old), new: SourceText($0.new),
                 map: EngravingMap(engraved: $0.old, current: $0.new))
        }
    }

    public var isEmpty: Bool { files.isEmpty }

    public static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public func move(_ pages: [EngravedPage]) -> [EngravedPage] {
        guard !files.isEmpty else { return pages }
        var resolved: [String: Int?] = [:]
        return pages.map { page in
            page.movingLinks { link in
                let index: Int?
                if let known = resolved[link.path] { index = known } else {
                    let p = Self.resolved(link.path)
                    index = files.firstIndex { $0.path == p }
                    resolved[link.path] = index
                }
                guard let index else { return link }
                let f = files[index]
                guard let at = f.old.index(of: link.position) else { return link }
                let offset = f.map.currentOffset(forEngraved: f.old.utf16Offset(of: at))
                let moved = f.new.position(of: f.new.index(utf16Offset: offset))
                return PointAndClickLocation(path: link.path, line: moved.line, character: moved.character,
                                             column: link.column + moved.character - link.position.character)
            }
        }
    }
}

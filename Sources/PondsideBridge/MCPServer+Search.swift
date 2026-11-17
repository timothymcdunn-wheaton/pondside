import Foundation

/// Read-only search and reading of the project's text files, for agents with
/// no shell or native file tools (Codex runs with its shell off). Both roles
/// see them: the score agent can find a definition in a kit or the patch, the
/// patch agent can grep its .scd and read the score's .ly. Confined to the
/// project folder; links are not followed out of it.
extension MCPServer {
    static let searchSkippedDirectories: Set<String> = [
        ".git", ".hg", ".svn", ".codex", ".claude", ".opencode", ".build", ".swiftpm",
        "renders", "build", "deriveddata", "node_modules",
    ]
    static let searchSkippedExtensions: Set<String> = [
        "wav", "wave", "aif", "aiff", "flac", "mp3", "mp4", "m4a", "ogg", "opus", "caf", "raw",
        "mid", "midi", "pdf", "png", "jpg", "jpeg", "gif", "webp", "heic", "ico", "icns", "svg",
        "zip", "gz", "bz2", "xz", "tar", "7z", "dmg", "pkg", "app", "bin", "o", "a", "dylib", "so",
        "ttf", "otf", "woff", "woff2", "sf2", "scsyndef", "pyc", "class", "eps", "ps",
    ]
    static let searchMaxFileBytes = 2_000_000

    var projectRoot: URL { project.standardizedFileURL.resolvingSymlinksInPath() }

    /// A path inside the project folder, or a refusal.
    func projectPath(_ given: String) throws -> URL {
        let url = (given.hasPrefix("/") ? URL(fileURLWithPath: given) : project.appendingPathComponent(given))
            .standardizedFileURL.resolvingSymlinksInPath()
        let root = projectRoot.path
        guard url.path == root || url.path.hasPrefix(root + "/") else {
            throw ToolFailure("\(given) is outside the project folder \(root)")
        }
        guard FileManager.default.fileExists(atPath: url.path) else { throw ToolFailure("no such file or folder: \(given)") }
        return url
    }

    func relative(_ url: URL) -> String {
        let root = projectRoot.path
        return url.path == root ? "." : String(url.path.dropFirst(root.count + 1))
    }

    /// Text files under `start` (a folder or one file), sorted, skipping
    /// links, VCS/agent/build/render folders, media, binaries and secrets.
    func searchableFiles(under start: URL) -> [URL] {
        func readable(_ url: URL) -> Bool {
            let name = url.lastPathComponent.lowercased()
            guard !name.hasPrefix(".env"), name != ".ds_store",
                  !Self.searchSkippedExtensions.contains(url.pathExtension.lowercased()),
                  let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= Self.searchMaxFileBytes,
                  let data = try? Data(contentsOf: url), !data.contains(0), String(data: data, encoding: .utf8) != nil
            else { return false }
            return true
        }
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: start.path, isDirectory: &isDirectory)
        guard isDirectory.boolValue else { return readable(start) ? [start] : [] }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let entries = FileManager.default.enumerator(at: start, includingPropertiesForKeys: keys) else { return [] }
        var result: [URL] = []
        for case let url as URL in entries {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isSymbolicLink == true { entries.skipDescendants(); continue }
            if values.isDirectory == true {
                if Self.searchSkippedDirectories.contains(url.lastPathComponent.lowercased()) { entries.skipDescendants() }
                continue
            }
            if values.isRegularFile == true, readable(url) { result.append(url.standardizedFileURL.resolvingSymlinksInPath()) }
        }
        return result.sorted { $0.path < $1.path }
    }

    func searchFiles(_ args: JSONValue) throws -> JSONValue {
        guard let pattern = args["pattern"]?.string, !pattern.isEmpty else { throw ToolFailure("Give pattern, the text (or regex) to find") }
        var options: NSRegularExpression.Options = []
        if args["ignore_case"]?.bool == true { options.insert(.caseInsensitive) }
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: args["regex"]?.bool == true ? pattern : NSRegularExpression.escapedPattern(for: pattern),
                                            options: options)
        } catch { throw ToolFailure("pattern is not a valid regular expression: \(error.localizedDescription)") }
        let start = try projectPath(args["path"]?.string ?? ".")
        let extensions = Set((args["extensions"]?.array ?? []).compactMap { $0.string?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
        let context = args["context"]?.int ?? 0
        guard (0...5).contains(context) else { throw ToolFailure("context must be 0–5 lines") }
        let limit = args["max_results"]?.int ?? 100
        guard (1...500).contains(limit) else { throw ToolFailure("max_results must be 1–500") }

        var files = searchableFiles(under: start)
        if !extensions.isEmpty { files = files.filter { extensions.contains($0.pathExtension.lowercased()) } }
        var matches: [JSONValue] = [], truncated = false, matchedFiles = Set<String>()
        scan: for file in files {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
            for (i, line) in lines.enumerated()
            where regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                guard matches.count < limit else { truncated = true; break scan }
                var match: [String: JSONValue] = ["file": .string(relative(file)), "line": .number(Double(i + 1)),
                                                  "text": .string(line)]
                if context > 0 {
                    func numbered(_ range: Range<Int>) -> JSONValue {
                        .array(range.map { .string("\($0 + 1)| \(lines[$0])") })
                    }
                    match["before"] = numbered(max(0, i - context)..<i)
                    match["after"] = numbered((i + 1)..<min(lines.count, i + 1 + context))
                }
                matches.append(.object(match))
                matchedFiles.insert(relative(file))
            }
        }
        return ["project": .string(projectRoot.path), "matches": .array(matches),
                "files_searched": .number(Double(files.count)), "files_matched": .number(Double(matchedFiles.count)),
                "truncated": .bool(truncated)]
    }

    func readFile(_ args: JSONValue) throws -> JSONValue {
        let target = try projectPath(args["file"]?.string ?? ".")
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory)
        if isDirectory.boolValue {
            guard args["from_line"] == nil, args["to_line"] == nil else { throw ToolFailure("Give a file when requesting line ranges") }
            return ["project": .string(projectRoot.path), "files": .array(searchableFiles(under: target).map { url in
                let lines = (try? String(contentsOf: url, encoding: .utf8))?.components(separatedBy: "\n").count ?? 0
                return ["file": .string(relative(url)), "line_count": .number(Double(lines))]
            })]
        }
        guard searchableFiles(under: target) == [target], let text = try? String(contentsOf: target, encoding: .utf8) else {
            throw ToolFailure("\(relative(target)) is not a readable text file (media, binary, secrets and files over 2 MB are skipped)")
        }
        let lines = text.components(separatedBy: "\n")
        let first = args["from_line"]?.int ?? 1
        guard first >= 1, first <= lines.count else { throw ToolFailure("from_line is outside the file") }
        let last = args["to_line"]?.int ?? min(lines.count, first + 199)
        guard last >= first, last <= lines.count, last - first < 500 else {
            throw ToolFailure("Read 1–500 existing lines per call; follow next_line for more")
        }
        let selected = lines[(first - 1)..<last]
        let exact = selected.joined(separator: "\n") + (last < lines.count ? "\n" : "")
        let numbered = zip(first...last, selected).map { "\($0)| \($1)" }.joined(separator: "\n")
        return ["file": .string(relative(target)), "path": .string(target.path),
                "line_count": .number(Double(lines.count)), "from_line": .number(Double(first)),
                "to_line": .number(Double(last)), "text": .string(exact), "numbered": .string(numbered),
                "next_line": last < lines.count ? .number(Double(last + 1)) : .null]
    }
}

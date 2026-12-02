import Foundation
import PondsideCore
import PondsideEngrave
import PondsideTiming
import PondsideLexicon

/// Pondside as an MCP server (stdio transport: one JSON-RPC message per
/// line). Tools are the headless half of the app — check, render, query,
/// cues, Lexicon checks — and the Lexicon's three tiers are resources, so
/// progressive disclosure happens by construction (DESIGN.md §3).
///
/// Vendor-neutral: any MCP client can launch `pondside mcp`.
public actor MCPServer {
    public static let serverName = "pondside"
    public static let serverVersion = "0.1.0"
    static let supportedProtocols = ["2025-06-18", "2025-03-26", "2024-11-05"]

    /// Where `\lexicon` resources come from: the standard scopes plus the
    /// project folder (the working directory unless told otherwise).
    let project: URL

    /// Which agent the server serves, when Pondside started it for one:
    /// each sees only its own tools and instructions, and edits only its
    /// own files (the score's, or the patch's), so the two never collide.
    public enum Role: String, Sendable {
        /// The lens's requests about the score (graphics, notation): `.ly`/`.ily` only.
        case graphics
        /// The patch agent: the SuperCollider patch and its doc only.
        case patch
    }

    let role: Role?
    let historyRoot: URL?
    let appSocketPath: String?

    public init(project: URL, role: Role? = nil, historyRoot: URL? = ShadowHistory.defaultRoot,
                appSocketPath: String? = RPCSocketServer.defaultPath) {
        self.project = project
        self.role = role
        self.historyRoot = historyRoot
        self.appSocketPath = appSocketPath
    }

    // MARK: Transport

    /// Reads requests from stdin until it closes, answering each on stdout.
    public func serveStdio() async {
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if let reply = await handle(line: line) {
                FileHandle.standardOutput.write(Data((reply + "\n").utf8))
            }
        }
    }

    /// One message in, at most one message out (notifications get none).
    public func handle(line: String) async -> String? {
        guard let data = line.data(using: .utf8), let message = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return Self.error(id: .null, code: -32700, message: "parse error").jsonString()
        }
        let id = message["id"]
        guard let method = message["method"]?.string else {
            return id == nil ? nil : Self.error(id: id ?? .null, code: -32600, message: "invalid request").jsonString()
        }
        let params = message["params"] ?? .object([:])
        do {
            let result = try await dispatch(method, params)
            guard let id else { return nil }
            return JSONValue.object(["jsonrpc": "2.0", "id": id, "result": result]).jsonString()
        } catch let e as RPCError {
            guard let id else { return nil }
            return Self.error(id: id, code: e.code, message: e.message).jsonString()
        } catch {
            guard let id else { return nil }
            return Self.error(id: id, code: -32603, message: "\(error)").jsonString()
        }
    }

    struct RPCError: Error {
        var code: Int
        var message: String
    }

    static func error(id: JSONValue, code: Int, message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(message)]]
    }

    // MARK: Methods

    func dispatch(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        switch method {
        case "initialize":
            if let run = AgentLog.inheritedRun() {
                let client = params["clientInfo"]?["name"]?.string ?? "?"
                run.log("mcp", "pondside mcp started for \(client) in \(project.lastPathComponent) (process \(ProcessInfo.processInfo.processIdentifier))",
                        level: .debug)
            }
            let asked = params["protocolVersion"]?.string ?? Self.supportedProtocols[0]
            let version = Self.supportedProtocols.contains(asked) ? asked : Self.supportedProtocols[0]
            return [
                "protocolVersion": .string(version),
                "capabilities": ["tools": [:], "resources": [:], "prompts": [:]],
                "serverInfo": ["name": .string(Self.serverName), "version": .string(Self.serverVersion)],
                "instructions": .string(role == .patch ? Self.patchInstructions : Self.instructions(for: role)),
            ]
        case "ping", "notifications/initialized", "notifications/cancelled":
            return [:]
        case "tools/list":
            return ["tools": .array(Self.tools(for: role).map(\.json))]
        case "tools/call":
            guard let name = params["name"]?.string else { throw RPCError(code: -32602, message: "tools/call needs a name") }
            let args = params["arguments"] ?? [:]
            // In a run Pondside started, each call goes into its log with its time.
            let run = AgentLog.inheritedRun()
            let started = Date()
            func logged(_ text: String, failed: Bool) {
                guard let run else { return }
                let ms = Date().timeIntervalSince(started) * 1000
                run.log("mcp", String(format: "%@ %@ in %.0f ms", name, failed ? "failed" : "answered", ms),
                        level: failed ? .warning : .info,
                        detail: "arguments: \(args.jsonString())\n\n" + text)
            }
            do {
                // Pictures go back as image content the model sees, not as text.
                if name == "page_image" {
                    let content = try pageImage(args)
                    logged("\(content.array?.count ?? 0) content parts", failed: false)
                    return ["content": content, "isError": false]
                }
                let text = try await callTool(name, args)
                logged(text, failed: false)
                return ["content": [["type": "text", "text": .string(text)]], "isError": false]
            } catch let e as RPCError {
                logged(e.message, failed: true)
                throw e
            } catch {
                logged("\(error)", failed: true)
                // Tool failures are results the model should see, not protocol errors.
                return ["content": [["type": "text", "text": .string("\(error)")]], "isError": true]
            }
        case "prompts/list":
            return ["prompts": .array(Self.skills.map { s -> JSONValue in
                ["name": .string(s.prompt), "description": .string(s.description)]
            })]
        case "prompts/get":
            guard let name = params["name"]?.string, let skill = Self.skills.first(where: { $0.prompt == name }),
                  let text = Self.skillText(skill) else {
                throw RPCError(code: -32602, message: "unknown prompt")
            }
            return ["description": .string(skill.description),
                    "messages": [["role": "user", "content": ["type": "text", "text": .string(text)]]]]
        case "resources/list":
            let lex = lexicon()
            var list: [JSONValue] = [
                ["uri": "pondside://patch-contract", "name": "Complete SuperCollider performance contract", "mimeType": "text/markdown"],
                ["uri": .string(ScoreContract.uri), "name": "Complete .ly editing contract", "mimeType": "text/markdown"],
                ["uri": "lexicon://index", "name": "Lexicon index", "mimeType": "application/json",
                 "description": "Tier 0: every entry's id, gloss, tags and param names, one line each"],
            ]
            for s in Self.skills {
                list.append(["uri": .string(s.uri), "name": .string(s.prompt), "mimeType": "text/markdown",
                             "description": .string(s.description)])
            }
            for id in lex.ids {
                list.append(["uri": .string("lexicon://entry/\(id)"), "name": .string(id), "mimeType": "text/markdown",
                             "description": .string(lex.entries[id]?.entry.gloss ?? "")])
            }
            return ["resources": .array(list)]
        case "resources/templates/list":
            return ["resourceTemplates": [
                ["uriTemplate": "lexicon://entry/{id}", "name": "Lexicon entry (tier 1)", "mimeType": "text/markdown"],
                ["uriTemplate": "lexicon://impl/{id}", "name": "Lexicon implementation (tier 2)", "mimeType": "text/x-lilypond"],
                ["uriTemplate": "skill://{skill}/{path}", "name": "A file of a skill (library, reference, script)", "mimeType": "text/plain"],
            ]]
        case "resources/read":
            guard let uri = params["uri"]?.string else { throw RPCError(code: -32602, message: "resources/read needs a uri") }
            AgentLog.inheritedRun()?.log("mcp", "read resource \(uri)", level: .debug)
            let (text, mime) = try readResource(uri)
            return ["contents": [["uri": .string(uri), "mimeType": .string(mime), "text": .string(text)]]]
        default:
            throw RPCError(code: -32601, message: "method not found: \(method)")
        }
    }

    func lexicon() -> Lexicon {
        Lexicon.load(Lexicon.standardScopes(project: project))
    }

    func readResource(_ uri: String) throws -> (String, String) {
        if uri == "pondside://patch-contract" { return (PatchContract.documentation, "text/markdown") }
        if uri == ScoreContract.uri { return (ScoreContract.documentation, "text/markdown") }
        let lex = lexicon()
        if uri == "lexicon://index" { return (lex.indexJSON(), "application/json") }
        if let skill = Self.skills.first(where: { $0.uri == uri }), let text = Self.skillText(skill) {
            return (text, "text/markdown")
        }
        if uri.hasPrefix("skill://") {
            let parts = uri.dropFirst("skill://".count).split(separator: "/", maxSplits: 1).map(String.init)
            if parts.count == 2, let skill = Self.skills.first(where: { $0.folder == parts[0] }),
               let text = Self.skillFile(skill, parts[1]) {
                return (text, parts[1].hasSuffix(".md") ? "text/markdown" : "text/plain")
            }
            throw RPCError(code: -32002, message: "no skill file \(uri)")
        }
        for (prefix, tier) in [("lexicon://entry/", 1), ("lexicon://impl/", 2)] where uri.hasPrefix(prefix) {
            let id = String(uri.dropFirst(prefix.count))
            if let text = tier == 1 ? lex.tier1(id) : lex.tier2(id) {
                return (text, tier == 1 ? "text/markdown" : "text/x-lilypond")
            }
            throw RPCError(code: -32002, message: "no Lexicon entry \(id)")
        }
        throw RPCError(code: -32002, message: "unknown resource \(uri)")
    }

    /// What every client is told first. Short on purpose: the skills hold
    /// the detail, and the user wants terse, fast turns. For the lens's
    /// graphics agent the marked range binds until the user widens it; any
    /// other agent asks for an example.
    static func instructions(for role: Role?) -> String {
        let scope = role == .graphics ? lensScope : exampleScope
        return """
    \(ScoreContract.notice)
    \(PatchContract.notice)
    Pondside scores are plain LilyPond files: read and edit them directly; the running app re-engraves on \
    every save. Be terse: act, then reply in one short line saying what changed ("Swell taller: peak \
    1.06 → 1.5."). No plans, recaps, options or offers; ask only when the score can't settle it.
    "Here", "this" and the like refer to the user's selection: call score_context with no arguments \
    first (a request from the lens already includes it). It returns the selected event or graphic, its staff's music, bar and moment, \
    and for a graphic drawn by the score's own code its definition and drawing procedure. For a range \
    with no drawing it also returns the root layout and a short definition index.
    \(scope)
    A graphic that should reach its system's end: lexicon://guide/graphics, "Reach the system's ends".
    A graphic that should show what the electronics do there: patch_context (no arguments: the marked range), \
    only then; it reads the patch and changes nothing.
    For graphic notation follow lexicon://guide/graphics. Graphics are always edited from the marked range \
    (selection.kind "graphic-section", made by ⌥-drag in the score): window the drawing so only the marked \
    box changes. A new graphic goes in the same marked range. If the marked range has no drawing and the \
    request is notation or layout (barlines, beams, clefs, spacing, noteheads), follow skill://lilypond and \
    edit the score's layout or helpers; do not force a Lexicon entry. Edit with the edit tool (exact text, or lines \
    as the context numbers them, always guarding each hunk with old text or expected_revision; no extra read is needed): it returns the app's engraving of the change, \
    so no separate check. Make the change big enough to see at a glance.
    Cue times, the mockup and SuperCollider handlers are Pondside's (cues, `pondside mockup`, `pondside \
    handlers`): never set up a second timing pipeline (skill://lilypond-supercollider). A patch with \
    `// pondside:` marks, or a request to migrate one: skill://sc-patch-migration. When something goes wrong \
    that the user must know, call warn_user; when you can't go on without their choice, ask_user (a dialog).
    Other skills, read only when needed: skill://lilypond (writing, spacing, debugging LilyPond), \
    skill://lilypond-contemporary-notation, skill://lilypond-electronics-staff; lexicon://guide/entries only \
    when no existing entry or combination will do. Lexicon: lexicon://index, lexicon://entry/{id}, \
    lexicon://impl/{id}; a skill's files are skill://<skill>/<path>.
    \(historyInstructions)
    \(Discoveries.howTo)
    """
    }

    /// Started from the lens: the marked range is the request's range.
    static let lensScope = """
    The marked range is the only range. If a request sounds as if it reaches past it ("all of them", \
    "every system", "many graphics stop short of the system's end"), ask_user first whether to change \
    only the marked range or every place it occurs (both as choices), and change only inside it until the \
    user picks the wider one; then the mark is an example of the cause, fixed everywhere it occurs.
    """

    /// Started elsewhere (a terminal): ask for an example rather than search.
    static let exampleScope = """
    One example is the fastest context. When the request is about something you'd have to find in the \
    engraving (a graphic, or a problem the user sees: "many graphics stop short of the system's end") and \
    there is no selection, or it isn't on an example, ask the user to select one (click it, or ⌥-drag over \
    it) and call score_context again: ask in your reply (ask_user, a dialog in the app, when no one is at \
    your prompt). Don't search renders, measure pixels or read whole files to find it. The example shows the cause; \
    a request about the whole score then fixes that cause everywhere it occurs, not just inside the example.
    """

    /// The patch agent's: short, the skill holds the detail.
    static let patchInstructions = """
    \(PatchContract.notice)
    You are Pondside's patch agent: you change the score's SuperCollider patch (patch/<score>.scd and the \
    files it loads), never the .ly files. Be terse: act, then reply in one short line saying what changed \
    ("Cue 12: reverb on the flute, mix 0.4 → 0.7 over 5 s.").
    The request comes with patch_context: the cue at the user's point, its handler's code (numbered), what \
    it touches, the collections there, the patch doc (outline + notes) and the SuperCollider Lexicon. Edit \
    with the edit tool by line or exact text without reading the file, always including old text as a guard \
    (or expected_revision); read other lines only by range. \
    Effects and pattern parts: sc_lexicon_entry, sc_lexicon_add. Verify with patch_check: it runs the \
    patch's code in sclang only (no audio, seconds) and returns errors, what the patch posted, and which \
    synths ran in the cue's window with their settings. Stop when that shows your change with no errors; \
    the app renders the mix itself. To see a value, postln it and check once more. Then keep the doc \
    current: patch_note on what you changed, with intent, not code. Follow skill://sc-patch-editing. warn_user when something fails; ask_user only when \
    two readings really differ.
    \(historyInstructions)
    \(Discoveries.howTo)
    """

    static let historyInstructions = """
    Project checkpoints: history_list (root .ly), history_read (revision, then path from its file list), \
    history_diff (from revision, optionally to another; otherwise compares with disk). These read \
    Pondside's separate history, not the user's Git repository, and never restore files. Only files \
    actually checkpointed are available: authored project text, including the patch; generated files, \
    binaries and Pondside configuration are excluded. Older checkpoints may contain only score files. Use them \
    for earlier versions or regressions; apply any requested changes with edit under your normal scope.
    """

    // MARK: Skills

    /// The two skills of DESIGN.md §7, the high-level one for working with
    /// the Lexicon's graphic entries and the low-level one for writing new
    /// entries, then every other bundled skill (LilyPond itself,
    /// contemporary notation, electronics staves, SuperCollider), found in
    /// `Core/Skills` with its description from SKILL.md's front matter.
    struct Skill {
        var folder: String
        var uri: String
        var prompt: String
        var description: String
    }

    static let guides = [
        Skill(folder: "graphic-notation", uri: "lexicon://guide/graphics", prompt: "graphic-notation",
              description: "Graphic notation from a marked range: score_context, one edit, check; window the drawing so only the box changes; terse requests (\"taller\", \"denser\") and new graphics in the same range"),
        Skill(folder: "lexicon-entries", uri: "lexicon://guide/entries", prompt: "lexicon-entries",
              description: "Writing new Lexicon entries: the graphics kit, the entry folder, LilyPond and Guile gotchas, checks"),
    ]

    static let skills: [Skill] = {
        guard let dir = Lexicon.coreDirectory?.appendingPathComponent("Skills"),
              let folders = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return guides }
        let others = folders.sorted().filter { f in !guides.contains { $0.folder == f } }.compactMap { folder -> Skill? in
            guard let text = try? String(contentsOf: dir.appendingPathComponent("\(folder)/SKILL.md"), encoding: .utf8) else { return nil }
            let description = text.split(separator: "\n").first { $0.hasPrefix("description:") }
                .map { $0.dropFirst("description:".count).trimmingCharacters(in: .whitespaces) } ?? folder
            return Skill(folder: folder, uri: "skill://\(folder)", prompt: folder, description: description)
        }
        return guides + others
    }()

    static func skillDirectory(_ s: Skill) -> URL? {
        Lexicon.coreDirectory?.appendingPathComponent("Skills/\(s.folder)")
    }

    /// SKILL.md, followed by the URIs of the skill's other files: its paths
    /// are relative to the skill, which an agent reaches only through us.
    static func skillText(_ s: Skill) -> String? {
        guard let dir = skillDirectory(s),
              let source = try? String(contentsOf: dir.appendingPathComponent("SKILL.md"), encoding: .utf8) else { return nil }
        let text = source.contains(ScoreContract.uri) ? source : ScoreContract.notice + "\n\n" + source
        let files = (FileManager.default.subpaths(atPath: dir.path) ?? []).sorted().filter { path in
            path != "SKILL.md" && !path.hasPrefix(".") && !path.contains("/.")
                && !((try? dir.appendingPathComponent(path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? true)
        }
        guard !files.isEmpty else { return text }
        return text + "\n\n---\nThis skill's files, read with resources/read (copy a library into the score's folder before including it):\n"
            + files.map { "- skill://\(s.folder)/\($0)" }.joined(separator: "\n") + "\n"
    }

    static func skillFile(_ s: Skill, _ path: String) -> String? {
        guard let dir = skillDirectory(s), !path.split(separator: "/").contains("..") else { return nil }
        return try? String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: Tools

    struct Tool {
        var name: String
        var description: String
        var properties: [String: JSONValue]
        var required: [String]

        var json: JSONValue {
            ["name": .string(name), "description": .string(description + (["edit", "edit_files", "graphic_insert"].contains(name) ? " " + ScoreContract.notice : "") + (["edit", "patch_migrate", "sc_lexicon_add"].contains(name) ? " " + PatchContract.notice : "")),
             "inputSchema": ["type": "object", "properties": .object(properties),
                             "required": .array(required.map { .string($0) })]]
        }
    }

    static let file: JSONValue = ["type": "string", "description": "Path to a .ly file (absolute, or relative to the server's directory)"]

    /// The tools a role sees (all of them for no role: the CLI, migration).
    static func tools(for role: Role?) -> [Tool] {
        guard let role else { return tools }
        // The score agent reads patch_context (trimmed: forScoreAgent) to draw what the electronics do.
        let patchOnly: Set<String> = ["patch_doc", "patch_note", "patch_check", "sc_lexicon_search",
                                      "sc_lexicon_entry", "sc_lexicon_add"]
        let graphicsOnly: Set<String> = ["read_source", "edit_files", "graphic_preview", "graphic_insert", "lexicon_propose", "lexicon_check", "lexicon_search",
                                         "lexicon_entry", "render", "query", "check", "page_image"]
        // The app renders the mix when a request ends: agents don't (MCPServer+AudioChecks.swift).
        let migration: Set<String> = audioChecks ? ["patch_migrate"] : ["patch_migrate", "mix"]
        switch role {
        case .graphics: return tools.filter { !patchOnly.contains($0.name) && !migration.contains($0.name) }
        case .patch: return tools.filter { !graphicsOnly.contains($0.name) && !migration.contains($0.name) }
        }
    }

    static let tools: [Tool] = [
        Tool(name: "edit", description: "Atomically edit a file without reading it first. Prefer from_line…to_line from the numbered context, with old as a required content guard (or supply expected_revision); exact old text is for small unique replacements. ALL ranges in one call address the SAME pre-edit snapshot: inserted lines never renumber other hunks, and all hunks apply together or none. Never split dependent hunks into separate calls. For .ly/.ily it waits for the app's engraving and returns check, new_diagnostics when a request baseline exists, and vector verification of the marked range (selected no-op, wholly-outside changes, boundary-crossing ambiguity) and last_edit (changed_page false: the edit left the whole page identical, so it had no effect); don't call check after it.",
             properties: ["file": ["type": "string", "description": "The file to edit (absolute, or relative to the server's directory)"],
                          "edits": ["type": "array", "description": "All hunks against the same pre-edit file snapshot",
                                    "items": ["type": "object", "properties": [
                                        "old": ["type": "string", "description": "Exact text to replace, or the expected text guarding a line range"],
                                        "new": ["type": "string", "description": "Its replacement (lines without number prefixes)"],
                                        "from_line": ["type": "integer", "description": "First line to replace in the original snapshot"],
                                        "to_line": ["type": "integer", "description": "Last line to replace (default from_line)"]],
                                              "required": ["new"]]],
                          "expected_revision": ["type": "string", "description": "Expected ContentHash revision of the complete file; without it, every hunk must include old text"],
                          "root": ["type": "string", "description": "The score's root .ly, when editing an .ily (for the check)"]],
             required: ["file", "edits"]),
        Tool(name: "edit_files", description: "Edit multiple existing score files in one coordinated transaction. Use for shared-measure additions/removals and matching wrappers across voices. All hunks address their file's pre-edit snapshot. All files are prepared and the complete score contract is validated before any write; revision checks and rollback protect the coordinated writes. Returns the root engraving check once; do not call check after it.",
             properties: ["root": ["type": "string", "description": "Root .ly score whose complete include graph is validated"],
                          "files": ["type": "array", "minItems": 1, "items": ["type": "object", "properties": [
                              "file": ["type": "string", "description": "Existing .ly/.ily in the root include graph"],
                              "edits": ["type": "array", "description": "All hunks against the same pre-edit file snapshot",
                                    "items": ["type": "object", "properties": [
                                        "old": ["type": "string", "description": "Exact text to replace, or the expected text guarding a line range"],
                                        "new": ["type": "string", "description": "Its replacement (lines without number prefixes)"],
                                        "from_line": ["type": "integer", "description": "First line to replace in the original snapshot"],
                                        "to_line": ["type": "integer", "description": "Last line to replace (default from_line)"]],
                                              "required": ["new"]]]],
                              "required": ["file", "edits"]]]],
             required: ["root", "files"]),
        Tool(name: "history_list", description: "List Pondside's project checkpoints, newest first, with revision, date and message. Read-only; uses the separate checkpoint history, never the user's Git repository. Checkpoints cover authored project text, including .ly/.ily and .scd files; generated files, binary files and Pondside configuration are excluded.",
             properties: ["file": file, "limit": ["type": "integer", "minimum": 1, "maximum": 100, "description": "Maximum checkpoints (default 20)"]], required: ["file"]),
        Tool(name: "history_read", description: "Inspect a Pondside checkpoint without restoring it. With no path, lists the files stored at the revision. With path, returns its exact text, even if the file no longer exists on disk. Paths are relative to the root score's folder.",
             properties: ["file": file, "revision": ["type": "string", "description": "Checkpoint revision from history_list (or HEAD)"],
                          "path": ["type": "string", "description": "Checkpoint file path from the stored file list; omit to list files"]], required: ["file", "revision"]),
        Tool(name: "history_diff", description: "Read a unified diff from a Pondside checkpoint to another checkpoint, or to the current files on disk when to is omitted. Does not restore or edit anything. Only files tracked in Pondside's checkpoint history participate; path optionally selects one file.",
             properties: ["file": file, "from": ["type": "string", "description": "Starting checkpoint revision"],
                          "to": ["type": "string", "description": "Ending checkpoint revision; omit for the files on disk"],
                          "path": ["type": "string", "description": "One file relative to the score's folder; omit for all checkpointed files"]], required: ["file", "from"]),
        Tool(name: "check", description: "Diagnostics (file, line, column, message) from LilyPond itself. When the app has the score open, waits for its engraving of the files as they are now (about a second, warm); otherwise compiles.",
             properties: ["file": file], required: ["file"]),
        Tool(name: "read_source", description: "Read current score source from disk, including shared definitions, every voice wrapper and layout/timeline anchors. Pass root only to list .ly/.ily files in its include graph; add file to read exact text and numbered lines. Reads at most 500 lines (200 by default); follow next_line until null. Use missing source to prepare one coordinated edit_files call; use text as an old guard. Does not engrave or write files.",
             properties: ["root": ["type": "string", "description": "Root .ly score"],
                          "file": ["type": "string", "description": "Existing .ly/.ily in root's include graph; relative paths resolve from the server's project directory"],
                          "from_line": ["type": "integer", "minimum": 1],
                          "to_line": ["type": "integer", "minimum": 1]], required: ["root"]),
        Tool(name: "search_files", description: "Grep the project's text files (.ly, .ily, .scd, .md, .toml, kits, dependencies, notes…) for a literal string, or a regex with regex: true. Returns file:line matches (paths relative to the score's folder), with context lines on request; truncated says more matched than max_results. Skips media, binaries, renders, build and VCS folders. Use it to find where something is defined or used before reading; it needs no shell. Read-only.",
             properties: ["pattern": ["type": "string", "description": "Text to find (literal unless regex is true)"],
                          "regex": ["type": "boolean", "description": "Treat pattern as a regular expression (ICU syntax); default false"],
                          "ignore_case": ["type": "boolean"],
                          "path": ["type": "string", "description": "Folder or file to search, relative to the score's folder (default the whole folder)"],
                          "extensions": ["type": "array", "items": ["type": "string"], "description": "Only these extensions, e.g. [\"scd\"] or [\"ly\", \"ily\"]"],
                          "context": ["type": "integer", "minimum": 0, "maximum": 5, "description": "Lines before and after each match (default 0)"],
                          "max_results": ["type": "integer", "minimum": 1, "maximum": 500, "description": "Default 100"]],
             required: ["pattern"]),
        Tool(name: "read_file", description: "Read any text file in the score's folder from disk (the patch .scd and its dependencies, the score's .ly/.ily, kits, notes, pondside.toml): exact text and numbered lines, at most 500 lines (200 by default); follow next_line until null. A folder (or no file) lists its text files with line counts. Read-only.",
             properties: ["file": ["type": "string", "description": "File or folder, relative to the score's folder (or absolute inside it)"],
                          "from_line": ["type": "integer", "minimum": 1],
                          "to_line": ["type": "integer", "minimum": 1]], required: []),
        Tool(name: "query", description: "List a score's musical events in order: kind, absolute pitches (Dutch names, c' = middle C), duration, and source line:character, for precise edits.",
             properties: ["file": file,
                          "from_line": ["type": "integer", "description": "First source line to include"],
                          "to_line": ["type": "integer", "description": "Last source line to include"]],
             required: ["file"]),
        Tool(name: "render", description: "Engrave a score for export (PDF, SVG or PNG) with point-and-click disabled. Returns the written files. To find where something is in the engraving, ask the user to select an example instead (score_context).",
             properties: ["file": file, "format": ["type": "string", "enum": ["pdf", "svg", "png"]],
                          "out": ["type": "string", "description": "Output directory (default: beside the score)"]],
             required: ["file"]),
        Tool(name: "page_image", description: pageImageDescription,
             properties: ["file": ["type": "string", "description": "A file of the open score (default: the front score)"],
                          "page": ["type": "integer", "minimum": 1, "description": "Page to show; without it, each system of the marked section (at most 4)"],
                          "system": ["type": "integer", "minimum": 1, "description": "One system of that page, counted from the top (default: the whole page)"],
                          "dpi": ["type": "integer", "minimum": 50, "maximum": 400, "description": "Default 200; the longer edge is capped at 2000 pixels"]],
             required: []),
        Tool(name: "cues", description: "Every electronics cue (\\ecue, and Lexicon entries with sounds) with moment, bar, beat, seconds and samples, timed exactly as the MIDI plays.",
             properties: ["file": file, "rate": ["type": "integer", "description": "Sample rate (default 48000)"]],
             required: ["file"]),
        Tool(name: "patch_audit", description: "Check the score's SuperCollider patch (or, without one, the folder's likeliest .scd) against Pondside's patch layout: what patch_migrate fixes by itself (automatic) and what is left for you (skill sc-patch-migration).",
             properties: ["file": file, "scd": ["type": "string", "description": "The patch, if not <score>.scd or pondside.toml's"]],
             required: ["file"]),
        Tool(name: "patch_migrate", description: "Make the patch a Pondside patch: wrap it in the mode, engine, cue and play sections, convert quark handlers, rename names the engine uses, feed SoundIn.ar(0) from ~live, add cue stubs, and mark each line left for you with a // pondside: comment. Writes <score>.scd (keeping an original it rewrites as .before-pondside.scd). Returns what it did and what is left, with lines.",
             properties: ["file": file, "scd": ["type": "string", "description": "Where the patch goes, if not <score>.scd or pondside.toml's"],
                          "from": ["type": "string", "description": "The file to migrate, if not the one patch_audit found"]],
             required: ["file"]),
        Tool(name: "mix", description: mixDescription,
             properties: ["file": file], required: ["file"]),
        Tool(name: "warn_user", description: "Tell the user something went wrong (a render that fails, a file you couldn't fix, a request you couldn't carry out): an alert in the running app. Not for progress or summaries.",
             properties: ["file": ["type": "string", "description": "The score (.ly) the work is for, so the alert shows on its window"],
                          "title": ["type": "string", "description": "A few words, e.g. \"The mix didn't render\""],
                          "message": ["type": "string", "description": "What went wrong and what the user can do, in one to three sentences"]],
             required: ["message"]),
        Tool(name: "ask_user", description: "Ask the user a clarifying question when you genuinely can't go on without their choice (two readings of a request; which cue an old timeline belongs to). A dialog in the running app; waits for the answer. Offer up to 4 short choices when you can.",
             properties: ["file": ["type": "string", "description": "The score (.ly) the work is for"],
                          "question": ["type": "string", "description": "One short question"],
                          "choices": ["type": "array", "items": ["type": "string"], "description": "Up to 4 short answers to offer"]],
             required: ["question"]),
        Tool(name: "answer_user", description: "Answer a question the user asked (not a change they asked for): a dialog in the running app, from which they can ask a follow-up. Markdown: short paragraphs, **bold**, *italic*, `code`, lists, ### headings. Doesn't wait.",
             properties: ["file": ["type": "string", "description": "The score (.ly) the work is for"],
                          "title": ["type": "string", "description": "A few words, e.g. \"Why the swell clips\""],
                          "answer": ["type": "string", "description": "The answer, in Markdown"]],
             required: ["answer"]),
        Tool(name: "lexicon_check", description: "Check a score's \\lexicon and \\startGraphic uses against the Lexicon: unknown entries, unknown params, values out of range.",
             properties: ["file": file], required: ["file"]),
        Tool(name: "score_context", description: "What \"here\" means: the user's selection in the running app (no arguments), or a point. The event, its staff's .ly, bar, moment (whole notes from the staff's start), the graphic at or around it (a Lexicon entry's params; or a graphic drawn by the score's own code: its command, start/stop, definition, drawing procedure and what it uses), the marked graphics range when the user ⌥-dragged (selection.kind \"graphic-section\": from/to edges, their x fractions, page x, and the moment at each edge interpolated from the engraved notes, and the selected range on each system), every cue (bar, beat, moment, seconds), and the system's first, last and next events. With no drawing at the point, code gives the root layout and a short definition index; use skill://lilypond for a notation/layout change, lexicon://guide/graphics for a drawing; section_support (the score's graphics helpers, staff_span for drawings that must reach the system's end) comes with a drawing and, in a score that draws its own graphics, everywhere. Call this first; the marked range is the only range. No example selected for a request about something in the engraving: ask the user to select one rather than searching.",
             properties: ["file": file,
                          "line": ["type": "integer", "description": "1-based line (omit to use the app's selection)"],
                          "character": ["type": "integer", "description": "0-based character on the line"]],
             required: []),
        Tool(name: "lexicon_search", description: "Find Lexicon entries for a description (\"grainy texture\", \"ripple\", \"wedge\"): tier 0 lines, best first.",
             properties: ["query": ["type": "string"], "limit": ["type": "integer"]], required: ["query"]),
        Tool(name: "lexicon_entry", description: "One entry's params (types, ranges, defaults, docs) and README pitfalls: tier 1.",
             properties: ["id": ["type": "string"]], required: ["id"]),
        Tool(name: "graphic_preview", description: "Engrave a graphic entry with given params over a span of bars on its own staff and return the SVG's path, to look at before inserting.",
             properties: ["id": ["type": "string"],
                          "params": ["type": "string", "description": "Scheme alist, e.g. ((height . (swell 3 0.5 4)) (seed . 2))"],
                          "bars": ["type": "integer", "description": "Span length in 4/4 bars (default 4)"],
                          "music": ["type": "string", "description": "Optional LilyPond for a staff above, e.g. the passage's music"],
                          "out": ["type": "string", "description": "Directory for the SVG (default: a temporary one)"]],
             required: ["id"]),
        Tool(name: "graphic_insert", description: "Insert a Lexicon graphic as a minimal edit: \\startGraphic on the event at the range start, \\stopGraphic on the event at the range stop or at a moment (a skip it falls inside is split), on the same staff; write lexicon.ily and include it in the root, then return the engraving/check and any marked-range vector verification.",
             properties: ["file": file, "id": ["type": "string"], "params": ["type": "string", "description": "Scheme alist"],
                          "expected_revision": ["type": "string", "description": "The source file revision returned by score_context; required so stale positions cannot insert into newer text"],
                          "start_line": ["type": "integer"], "start_character": ["type": "integer"],
                          "stop_line": ["type": "integer"], "stop_character": ["type": "integer"],
                          "stop_moment": ["type": "string", "description": "Stop at this moment (whole notes, e.g. \"221/8\") instead of an event"],
                          "root": ["type": "string", "description": "The score's root file, if not `file`"]],
             required: ["file", "id", "expected_revision", "start_line", "start_character"]),
        Tool(name: "patch_context", description: "What the electronics do at a point in the score: the cue there (or named), its handler's code with line numbers, its window (until the next cue), what the handler touches (SynthDefs, patterns, buses, with code), the pitch collections around it, the patch doc (outline + notes, stale ones flagged), every cue and the SuperCollider Lexicon. No arguments: the user's selection in the app (a marked range: its start; pass cue for a later cue in it). A patch request from the lens already includes it. Score agent: only when a graphic should show what the electronics do; read-only, with notes (the doc's notes on the overview, the cue and what it touches) in place of the doc, and without stale notes, the Lexicon or the patch's discoveries.",
             properties: ["file": ["type": "string", "description": "The score (.ly)"],
                          "line": ["type": "integer", "description": "1-based line in the score (omit for the app's selection)"],
                          "character": ["type": "integer", "description": "0-based character on the line"],
                          "cue": ["type": "string", "description": "A cue's name (\"12\") instead of a point"]],
             required: []),
        Tool(name: "patch_doc", description: "The patch's doc (patch/<name>.patch.md): its outline rebuilt from the code (every SynthDef, pattern, proxy, bus, buffer, function, cue handler and live block, with file:lines) and the notes on intent kept under each item, stale ones flagged. The patch agent's memory: read it before searching the patch.",
             properties: ["file": file], required: ["file"]),
        Tool(name: "patch_note", description: "Write the note on one item of the patch doc (its key as the outline gives it, e.g. \"cue cue-12\", \"synthdef \\\\grain\", \"pattern ~cloud\", or \"overview\"): what it is for and why, in a few lines, not the code. Replaces the old note; stamps it with the code's hash so it goes stale when the code changes. Empty note removes it.",
             properties: ["file": file, "item": ["type": "string"], "note": ["type": "string"]], required: ["file", "item", "note"]),
        Tool(name: "patch_check", description: audioChecks ? audioPatchCheckDescription : "Verify the patch in seconds: run its code in sclang only, as the mix would (setup, then the piece on the score's clock to the end of the cue's window, or through the piece without a cue), with no audio rendered. Returns setup and cue errors, what the patch posted (under the cue it was posted in: postln a value to see it), and the server activity per SynthDef in the window: synths started, still running from before, released or freed, controls set, control buses set. Also rebuilds the patch doc and lists notes the change made stale. The app renders the mix when the request ends.",
             properties: ["file": file, "cue": ["type": "string", "description": "The cue whose window to report (its name); omit for the whole piece"]],
             required: ["file"]),
        Tool(name: "sc_lexicon_search", description: "Find SuperCollider Lexicon entries (effects, synths, pattern parts) for a description (\"echo\", \"grainy cloud\", \"getting denser\"): one line each, best first.",
             properties: ["query": ["type": "string"], "limit": ["type": "integer"]], required: ["query"]),
        Tool(name: "sc_lexicon_entry", description: "One SuperCollider Lexicon entry in full: how to call it, params with defaults, usage, README and code.",
             properties: ["id": ["type": "string"]], required: ["id"]),
        Tool(name: "sc_lexicon_add", description: "Make SuperCollider Lexicon entries available to the patch: (re)writes patch/dependencies/sc-lexicon.scd with them and what they require, and loads it after the engine. Then call them in a handler (\\lx_reverb_mono on ~live, ~lx[\\cloud], …).",
             properties: ["file": file, "ids": ["type": "array", "items": ["type": "string"]]], required: ["file", "ids"]),
        Tool(name: "discovery_search", description: "Search what Pondside's agents found out before (gotchas, syntax that works, how LilyPond, SuperCollider or Pondside really behave): the global discoveries file and the project's. Returns the matching entries in full, best first. Search before debugging an error or trying unfamiliar syntax.",
             properties: ["query": ["type": "string", "description": "Words for the problem, e.g. \"guile string-match\", \"Pfx tail cut off\""],
                          "scope": ["type": "string", "enum": ["all", "project", "global"], "description": "Default all"],
                          "file": ["type": "string", "description": "The score (.ly), for the project's file (default: the server's folder)"],
                          "limit": ["type": "integer", "description": "Default 5"]],
             required: ["query"]),
        Tool(name: "discovery_note", description: "Record a discovery once it is verified: something non-obvious that cost a retry and will save the next request one. scope project (this score's quirks, pondside-discoveries.md beside it, given to every request) or global (true in any score; Application Support/Pondside/Discoveries.md, found with discovery_search). The text says the symptom, the cause and what works, in a few lines with the exact syntax. The same title replaces its entry (search first and update rather than duplicate); empty text removes it.",
             properties: ["title": ["type": "string", "description": "One line naming the gotcha, e.g. \"Guile 3 has no string-match\""],
                          "text": ["type": "string", "description": "Symptom, cause, fix (Markdown, with code)"],
                          "scope": ["type": "string", "enum": ["project", "global"]],
                          "tags": ["type": "array", "items": ["type": "string"], "description": "A few words to find it by: lilypond, guile, supercollider, pattern, …"],
                          "role": ["type": "string", "enum": ["graphics", "patch", "any"], "description": "Which agent it is for (default: yours)"],
                          "file": ["type": "string", "description": "The score (.ly), for scope project (default: the server's folder)"]],
             required: ["title", "text", "scope"]),
        Tool(name: "lexicon_propose", description: "Write a new entry as a draft in the project's Lexicon/drafts/ (validated; usable in the score at once). The user accepts or rejects it; never promote it yourself.",
             properties: ["id": ["type": "string"], "entry_toml": ["type": "string"], "impl": ["type": "string"],
                          "readme": ["type": "string"]],
             required: ["id", "entry_toml", "impl", "readme"]),
    ]

    func path(_ args: JSONValue) throws -> URL {
        guard let f = args["file"]?.string else { throw RPCError(code: -32602, message: "missing argument: file") }
        let url = f.hasPrefix("/") ? URL(fileURLWithPath: f) : project.appendingPathComponent(f)
        guard FileManager.default.fileExists(atPath: url.path) else { throw ToolFailure("no such file: \(url.path)") }
        return url.standardizedFileURL
    }

    struct ToolFailure: Error, CustomStringConvertible {
        var description: String
        init(_ d: String) { description = d }
    }

    func lilypond(for source: URL) async throws -> LilyPondInstallation {
        let installs = await ToolchainDetector().detectLilyPond()
        let declared = (try? String(contentsOf: source, encoding: .utf8)).flatMap(LilyPondVersion.declared(in:))
        guard let lily = ToolchainDetector.select(from: installs, for: declared) else {
            throw ToolFailure("LilyPond is not installed (run the Pondside installer, or brew install lilypond)")
        }
        return lily
    }

    func projectHistory(_ name: String, _ args: JSONValue) async throws -> String {
        let score = try path(args)
        guard score.pathExtension.lowercased() == "ly" else { throw ToolFailure("file must be the root .ly score") }
        guard let historyRoot else { throw ToolFailure("no Application Support folder for Pondside history") }
        let history = ShadowHistory(score: score, root: historyRoot)
        func storedPath() throws -> URL? {
            guard let path = args["path"]?.string else { return nil }
            guard !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else {
                throw ToolFailure("path must be relative to the score's folder, without ..")
            }
            return history.workTree.appendingPathComponent(path).standardizedFileURL
        }
        switch name {
        case "history_list":
            let limit = args["limit"]?.int ?? 20
            guard (1...100).contains(limit) else { throw ToolFailure("limit must be between 1 and 100") }
            let checkpoints = try await history.checkpoints(limit: limit)
            return JSONValue.object(["checkpoints": .array(checkpoints.map {
                ["revision": .string($0.revision), "date": .string($0.date), "message": .string($0.message)]
            })]).jsonString(pretty: true)
        case "history_read":
            guard let revision = args["revision"]?.string else { throw ToolFailure("missing argument: revision") }
            let resolved = try await history.resolveRevision(revision)
            if let file = try storedPath() {
                return JSONValue.object(["revision": .string(resolved), "path": .string(args["path"]?.string ?? ""),
                                         "text": .string(try await history.text(of: file, at: resolved))]).jsonString(pretty: true)
            }
            return JSONValue.object(["revision": .string(resolved),
                                     "files": .array(try await history.files(at: resolved).map(JSONValue.string))]).jsonString(pretty: true)
        default:
            guard let from = args["from"]?.string else { throw ToolFailure("missing argument: from") }
            let diff = try await history.diff(from: from, to: args["to"]?.string, file: try storedPath())
            return JSONValue.object(["diff": .string(diff)]).jsonString(pretty: true)
        }
    }

    static let pageImageDescription = "Look at the app's current engraving: a PNG of each system of the marked section, or of a page (or one system of it), from what the canvas shows, with no new engraving. A last resort, after the edit verification can't settle it: last_edit.changed_page is false and you can't see why, verification is inconclusive, or the person says it still looks wrong. Read the picture against what you meant to change, and say what you see; the vector verification stays the check of what changed."

    /// `page_image`: the app's pictures, as MCP image content with a line of
    /// text saying what each one shows.
    func pageImage(_ args: JSONValue) throws -> JSONValue {
        guard role != .patch else { throw ToolFailure("page_image is a score-agent tool") }
        var params: [String: JSONValue] = [:]
        if let f = args["file"]?.string { params["path"] = .string(try path(["file": .string(f)]).path) }
        for key in ["page", "system", "dpi"] { if let v = args[key], v.number != nil { params[key] = v } }
        let reply: JSONValue
        do {
            reply = try RPCClient.call("document.pageImage", .object(params))
        } catch let e as RPCSocketServer.Failure where e.description.hasPrefix("Pondside is not running") {
            throw ToolFailure("Pondside isn't running, so there is no engraving to look at")
        }
        let images = reply["images"]?.array ?? []
        guard !images.isEmpty else { throw ToolFailure("The app couldn't draw that region") }
        var content: [JSONValue] = [["type": "text", "text": .string("Engraving: \(reply["engraving"]?.string ?? "unknown"). Page units, y down.")]]
        for image in images {
            guard let png = image["png"]?.string else { continue }
            let page = image["page"]?.int ?? 0
            let system = image["system"]?.int.map { ", system \($0)" } ?? ""
            content.append(["type": "text", "text": .string("Page \(page)\(system), rect \(image["rect"]?.jsonString() ?? "?"):")])
            content.append(["type": "image", "data": .string(png), "mimeType": "image/png"])
        }
        return .array(content)
    }

    func callTool(_ name: String, _ args: JSONValue) async throws -> String {
        switch name {
        case "history_list", "history_read", "history_diff":
            return try await projectHistory(name, args)
        case "check":
            let source = try path(args)
            if let fromApp = await appCheck(source) { return fromApp }
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-mcp-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: scratch) }
            let result = try await LilyPondEngraver(installation: try await lilypond(for: source))
                .engrave(source, purpose: .canvas, outputDirectory: scratch)
            // Pondside's own canvas options aren't the score's problems.
            let diagnostics: [JSONValue] = result.diagnostics.filter { !$0.message.hasPrefix("ignoring unsupported formats") }.map { d -> JSONValue in
                let file: JSONValue = d.file.map(JSONValue.string) ?? .null
                let line: JSONValue = d.line.map { JSONValue.number(Double($0)) } ?? .null
                let column: JSONValue = d.column.map { JSONValue.number(Double($0)) } ?? .null
                return ["severity": .string(d.severity.rawValue), "file": file, "line": line, "column": column,
                        "message": .string(d.message)]
            }
            let ok = result.errors.isEmpty && result.succeeded
            var report: [String: JSONValue] = ["ok": .bool(ok), "pages": .number(Double(result.outputFiles.count)),
                                               "diagnostics": .array(diagnostics)]
            if !ok { report["log"] = .string(CompilerLog.tail(result.messages)) }
            // The score's files, to tell whether automatic line breaks are off.
            let sources = SourceGraph.load(root: source).files.map(\.text)
            let overflows = SystemOverflow.json(svgs: result.outputFiles, sources: sources)
            if !overflows.isEmpty { report["overflows"] = .array(overflows) }
            return JSONValue.object(report).jsonString(pretty: true)
        case "search_files":
            return try searchFiles(args).jsonString(pretty: true)
        case "read_file":
            return try readFile(args).jsonString(pretty: true)
        case "read_source":
            return try readSource(args).jsonString(pretty: true)
        case "query":
            let source = try path(args)
            let text = try String(contentsOf: source, encoding: .utf8)
            return ScoreQuery.events(in: text, fromLine: args["from_line"]?.int, toLine: args["to_line"]?.int)
                .jsonString(pretty: true)
        case "render":
            let source = try path(args)
            guard let format = ExportFormat(rawValue: args["format"]?.string ?? "pdf") else { throw ToolFailure("format must be pdf, svg or png") }
            let out = args["out"]?.string.map { URL(fileURLWithPath: $0) } ?? source.deletingLastPathComponent()
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-mcp-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: scratch) }
            let result = try await LilyPondEngraver(installation: try await lilypond(for: source))
                .engrave(source, purpose: .export(format), outputDirectory: scratch)
            guard result.succeeded else {
                throw ToolFailure("render failed:\n" + result.diagnostics.map { "\($0.line.map(String.init) ?? "?"): \($0.message)" }.joined(separator: "\n"))
            }
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            var written: [JSONValue] = []
            for f in result.outputFiles {
                let dest = out.appendingPathComponent(f.lastPathComponent)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: f, to: dest)
                written.append(.string(dest.path))
            }
            return JSONValue.object(["files": .array(written)]).jsonString(pretty: true)
        case "cues":
            let source = try path(args)
            let log = try await TimingDump.run(try await lilypond(for: source), source: source)
            let lex = Lexicon.load(Lexicon.standardScopes(project: source.deletingLastPathComponent()))
            let sheet = CueSheet(log: log, score: source.lastPathComponent, sampleRate: args["rate"]?.int ?? 48000,
                                 soundParams: { lex.soundParams(entry: $0, params: $1, beatDur: $2, spanDur: $3, tempo: $4) })
            return String(decoding: try sheet.json(), as: UTF8.self)
        case "patch_audit", "patch_migrate":
            let source = try path(args)
            let configured = try args["scd"]?.string.map { try path(["file": .string($0)]) }
                ?? (try? ProjectConfig.find(from: source))?.handlers
            let target = PatchMigration.patchURL(score: source, configured: configured)
            let found: (source: URL, target: URL, findings: [PatchMigration.Finding])?
            if let from = try args["from"]?.string.map({ try path(["file": .string($0)]) }) {
                found = (from, target, PatchMigration.audit(try String(contentsOf: from, encoding: .utf8)))
            } else {
                found = PatchMigration.candidate(score: source, configured: configured)
            }
            let marked = PatchMigration.allMarks(patch: target)
                .map { "- \($0.file):\($0.line): \($0.text)" }.joined(separator: "\n")
            guard let c = found else {
                guard FileManager.default.fileExists(atPath: target.path) else { return "There is no .scd beside the score." }
                return marked.isEmpty ? "Nothing to do: \(target.lastPathComponent) is a Pondside patch with no findings and no marks."
                    : "No new findings. Marked lines still to fix (fix each, then delete its mark):\n\(marked)"
            }
            func show(_ fs: [PatchMigration.Finding], _ file: URL) -> String {
                fs.map { f in "- " + (f.line.map { "\(f.file ?? file.lastPathComponent):\($0): " } ?? "") + f.message }.joined(separator: "\n")
            }
            if name == "patch_audit" {
                let auto = c.findings.filter(\.automatic), manual = c.findings.filter { !$0.automatic }
                return "\(c.source.path) → \(c.target.path)\npatch_migrate does:\n\(show(auto, c.source))\nleft for you:\n\(show(manual, c.source))"
                    + (marked.isEmpty ? "" : "\nMarked lines still to fix:\n\(marked)")
            }
            var sheet: CueSheet?
            if let log = try? await TimingDump.run(try await lilypond(for: source), source: source) {
                sheet = CueSheet(log: log, score: source.lastPathComponent)
            }
            let (result, backup, moved) = try PatchMigration.write(score: source, source: c.source, target: c.target, sheet: sheet)
            return "Wrote \(c.target.path)" + (backup.map { " (original kept as patch/\($0.lastPathComponent))" } ?? "")
                + (moved.isEmpty ? "" : ". Moved: " + moved.joined(separator: "; "))
                + ".\nDone:\n\(show(result.applied, c.source))\nLeft for you, each line marked // pondside: (fix it, then remove the mark):\n"
                + (result.manual.isEmpty ? "- nothing" : show(result.manual, c.target))
        case "mix":
            let source = try path(args)
            let config = try? ProjectConfig.find(from: source)
            guard let patch = PatchRender.patch(for: source, configured: config?.handlers) else {
                return "No Pondside patch for \(source.lastPathComponent) (patch_migrate makes one)."
            }
            let wav = HandlerSync.Layout.mockup(score: source)
            guard FileManager.default.fileExists(atPath: wav.path) else { return "No mockup yet (\(wav.lastPathComponent)): the app writes it after an engraving." }
            guard let sclang = SuperColliderToolchain.findSclang(configured: config?.sclang?.path) else { return "SuperCollider isn't installed." }
            let out = PatchRender.output(for: source)
            do {
                let problems = try await PatchRender.render(sclang: sclang, patch: patch, wav: wav, out: out)
                return "Rendered \(out.lastPathComponent)." + (problems.isEmpty ? "" : " Errors in cues (each stopped that cue):\n" + problems.joined(separator: "\n"))
            } catch {
                return "Didn't render. \(error)"
            }
        case "answer_user":
            var params: [String: JSONValue] = ["role": .string(role?.rawValue ?? "graphics")]
            if let f = args["file"]?.string { params["path"] = .string(try path(["file": .string(f)]).path) }
            for k in ["title", "answer"] { if let v = args[k] { params[k] = v } }
            guard (try? RPCClient.call("document.answer", .object(params))) != nil else {
                return "Pondside isn't running (or has no score open), so nobody saw this: give the answer in your final reply instead."
            }
            return "Shown to the user. End with a one-line final reply; don't repeat the answer."
        case "warn_user", "ask_user":
            var params: [String: JSONValue] = [:]
            if let f = args["file"]?.string { params["path"] = .string(try path(["file": .string(f)]).path) }
            for k in ["title", "message", "question", "choices"] { if let v = args[k] { params[k] = v } }
            let method = name == "warn_user" ? "document.warn" : "document.ask"
            guard let reply = try? RPCClient.call(method, .object(params)) else {
                return "Pondside isn't running (or has no score open), so nobody saw this: say it in your final reply instead."
            }
            if name == "warn_user" { return "Shown to the user." }
            return reply["answered"] == .bool(true) ? "The user answered: \(reply["answer"]?.string ?? "")"
                : "The user skipped the question: make the conservative choice, and say what you assumed."
        case "lexicon_check":
            let source = try path(args)
            let problems = lexicon().check(try String(contentsOf: source, encoding: .utf8))
            if problems.isEmpty { return "No problems: every \\lexicon use names a known entry with valid params." }
            return problems.map { "line \($0.line): \($0.message)" }.joined(separator: "\n")
        case "score_context":
            if let f = args["file"]?.string, let line = args["line"]?.int {
                let source = try path(["file": .string(f)])
                let character = args["character"]?.int ?? 0
                // The app knows more (the system, the cues, unsaved text): ask it first.
                if let app = try? RPCClient.call("document.context", ["path": .string(source.path), "line": .number(Double(line)),
                                                                      "character": .number(Double(character))]) {
                    return app.jsonString(pretty: true)
                }
                let text = try String(contentsOf: source, encoding: .utf8)
                let files = Self.neighbours(of: source)
                let root: ScoreGraphic.File? = source.pathExtension.lowercased() == "ly"
                    ? (source.path, text)
                    : files.first { $0.path.hasSuffix("/score.ly") || $0.path == "score.ly" }
                        ?? files.first { $0.path.hasSuffix(".ly") }
                return ScoreContext.describe(text: text, file: source.path, line: line, character: character,
                                             files: files, root: root).jsonString(pretty: true)
            }
            do {
                return try RPCClient.call("document.context", [:]).jsonString(pretty: true)
            } catch {
                throw ToolFailure("Pondside isn't running, so there is no selection: pass file and line")
            }
        case "lexicon_search":
            let lines = lexicon().search(args["query"]?.string ?? "", limit: args["limit"]?.int ?? 8)
            return lines.isEmpty ? "No entries match. Try other words, or lexicon://index for all." : lines.joined(separator: "\n")
        case "lexicon_entry":
            guard let id = args["id"]?.string, let text = lexicon().tier1(id) else { throw ToolFailure("no Lexicon entry \(args["id"]?.string ?? "")") }
            return text
        case "graphic_preview":
            return try await preview(args)
        case "graphic_insert":
            let source = try path(args)
            guard let id = args["id"]?.string, lexicon().entries[id] != nil else { throw ToolFailure("no Lexicon entry \(args["id"]?.string ?? "")") }
            let text = try String(contentsOf: source, encoding: .utf8)
            guard args["expected_revision"]?.string == ContentHash(text).description else {
                throw ToolFailure("graphic_insert needs the current score_context revision. Refresh the context and retry; nothing was written.")
            }
            let params = args["params"]?.string ?? "()"
            let start = (args["start_line"]?.int ?? 0, args["start_character"]?.int ?? 0)
            let new: String
            if let line = args["stop_line"]?.int {
                new = try GraphicEdit.insert(into: text, id: id, params: params, start: start,
                                             stop: (line, args["stop_character"]?.int ?? 0))
            } else if let moment = stopMoment(args) {
                new = try GraphicEdit.insert(into: text, id: id, params: params, start: start, stopMoment: moment)
            } else {
                throw ToolFailure("give stop_line and stop_character or stop_moment")
            }
            let problems = lexicon().check(new)
            guard problems.isEmpty else {
                throw ToolFailure(problems.map { "line \($0.line): \($0.message)" }.joined(separator: "\n"))
            }
            let explicitRoot = try args["root"]?.string.map { try path(["file": .string($0)]) }
            let contractRoot = try editingRoot(source: source, explicit: explicitRoot)
            var revisions = [source.standardizedFileURL: ContentHash(text)]
            for file in SourceGraph.load(root: contractRoot).files where file.url.standardizedFileURL != source.standardizedFileURL {
                revisions[file.url.standardizedFileURL] = ContentHash(file.text)
            }
            var replacements = [source.standardizedFileURL: new]
            let rootText = source == contractRoot ? new : try String(contentsOf: contractRoot, encoding: .utf8)
            if !rootText.contains("\\include \"lexicon.ily\"") {
                replacements[contractRoot.standardizedFileURL] = GraphicEdit.withLexiconInclude(rootText)
            }
            try ScoreContract.validateEdits(replacements, root: contractRoot)
            if try !applyViaApp(expected: revisions, replacements: replacements, root: contractRoot) {
                try ProjectSourceTransaction.replace(expected: revisions, replacements: replacements)
            }
            let root = contractRoot
            let include = try GraphicEdit.prepareLexiconInclude(root: root, lexicon: lexicon(), updateRoot: false)
            let done = "Inserted \(id) in \(source.lastPathComponent); wrote \(include.lastPathComponent)."
            if let fromApp = await appCheck(root) { return done + " check:\n" + fromApp }
            return done + " check:\n" + (try await callTool("check", ["file": .string(root.path)]))
        case "edit_files":
            return try await editFiles(args)
        case "edit":
            return try await edit(args)
        case "patch_context":
            let context = try await patchContext(args)
            return (role == .graphics ? Self.forScoreAgent(context) : context).jsonString(pretty: true)
        case "patch_doc":
            let patch = try patchFile(for: try path(args))
            let doc = try PatchDoc.update(patch: patch)
            return doc.text + (doc.stale.isEmpty ? "" : "\nStale notes (the code changed since): " + doc.stale.joined(separator: ", "))
        case "patch_note":
            let patch = try patchFile(for: try path(args))
            let key = try PatchDoc.setNote(patch: patch, key: args["item"]?.string ?? "", text: args["note"]?.string ?? "")
            return "Noted \(key) in \(PatchDoc.url(patch: patch).lastPathComponent)."
        case "discovery_search":
            return try discoverySearch(args)
        case "discovery_note":
            return try discoveryNote(args)
        case "patch_check":
            return try await patchCheck(args)
        case "sc_lexicon_search":
            let lines = SCLexicon.load(project: project).search(args["query"]?.string ?? "", limit: args["limit"]?.int ?? 8)
            return lines.isEmpty ? "No entries match; the patch's own code may already do it (patch_doc)." : lines.joined(separator: "\n")
        case "sc_lexicon_entry":
            guard let id = args["id"]?.string, let text = SCLexicon.load(project: project).describe(id) else {
                throw ToolFailure("no SuperCollider Lexicon entry \(args["id"]?.string ?? ""); sc_lexicon_search finds them")
            }
            return text
        case "sc_lexicon_add":
            let source = try path(args)
            let patch = try patchFile(for: source)
            let ids = (args["ids"]?.array ?? []).compactMap(\.string) + (args["ids"]?.string.map { [$0] } ?? [])
            let (all, inserted) = try PatchContext.addLexiconReportingShift(ids, patch: patch, lexicon: SCLexicon.load(project: source.deletingLastPathComponent()))
            return "dependencies/\(SCLexiconInclude.fileName) now has \(all.joined(separator: ", "))."
                + (inserted.map { " The patch now loads it at line \($0): every line of \(patch.lastPathComponent) after it is one further down than your context says (add 1, or edit by old text)." }
                   ?? " The patch already loads it.")
        case "lexicon_propose":
            guard let id = args["id"]?.string else { throw ToolFailure("missing id") }
            let dir = try Lexicon.propose(id: id, toml: args["entry_toml"]?.string ?? "", impl: args["impl"]?.string ?? "",
                                          readme: args["readme"]?.string ?? "", project: project)
            return "Draft written to \(dir.path). Preview it with graphic_preview, show the user, and let them accept it (pondside lexicon promote \(id)) or reject it."
        default:
            throw RPCError(code: -32602, message: "unknown tool: \(name)")
        }
    }

    /// The moment `stop_moment` names (whole notes, e.g. 221/8); the marked
    /// range's end edge is the only source of a stop.
    func stopMoment(_ args: JSONValue) -> Rational? {
        guard let m = args["stop_moment"]?.string else { return nil }
        return Rational(parsing: m)
    }

    /// The score's diagnostics from the running app, once it has engraved
    /// the files as they are now; nil when the app doesn't have the score
    /// open or doesn't start a compile in time (then `check` compiles).
    func appCheck(_ source: URL) async -> String? {
        func document() -> JSONValue? {
            guard let docs = (try? RPCClient.call("app.documents"))?.array else { return nil }
            return docs.first { d in
                d["files"]?.array?.contains { $0.string.map { URL(fileURLWithPath: $0).standardizedFileURL.path == source.path } ?? false } ?? false
            }
        }
        guard let first = document() else { return nil }
        let files = (first["files"]?.array ?? []).compactMap(\.string)
        let written = files.compactMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }.max() ?? .distantPast
        let deadline = Date().addingTimeInterval(60)
        var nudge = Date().addingTimeInterval(3)
        var nudged = false
        while Date() < deadline {
            guard let doc = document() else { return nil }
            let started = doc["started"]?.number.map { Date(timeIntervalSince1970: $0) } ?? .distantPast
            let status = doc["status"]?.string ?? ""
            if status == "noLilyPond" { return nil }
            if started >= written, status != "compiling" {
                let diagnostics = doc["diagnostics"]?.array ?? []
                let failed = diagnostics.contains { d in
                    let severity = d["severity"]?.string ?? ""
                    return severity == Diagnostic.Severity.error.rawValue || severity == Diagnostic.Severity.fatal.rawValue
                        || severity == Diagnostic.Severity.programmingError.rawValue
                }
                let ok = status.hasPrefix("clean") && !failed
                var report: [String: JSONValue] = ["ok": .bool(ok), "status": .string(status), "diagnostics": .array(diagnostics),
                                                   "from": "the running app"]
                if let new = doc["new_diagnostics"] { report["new_diagnostics"] = new }
                if let overflows = doc["overflows"] { report["overflows"] = overflows }
                if let verification = doc["verification"], verification != .null { report["verification"] = verification }
                if !ok, let reply = try? RPCClient.call("document.log", ["path": .string(source.path)]),
                   let log = reply["log"]?.string, !log.isEmpty {
                    report["log"] = .string(log)
                }
                return JSONValue.object(report).jsonString(pretty: true)
            }
            if started < written, status != "compiling", Date() > nudge {
                // The app hasn't picked the change up: ask it once, then compile here.
                if nudged { return nil }
                _ = try? RPCClient.call("document.engrave", ["path": .string(source.path)])
                nudged = true
                nudge = Date().addingTimeInterval(5)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    /// The .ly and .ily files beside `source`: where a graphic's definition
    /// is looked for when the app isn't running.
    static func neighbours(of source: URL) -> [ScoreGraphic.File] {
        let dir = source.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.sorted().filter { $0.hasSuffix(".ly") || $0.hasSuffix(".ily") }.compactMap { name in
            let url = dir.appendingPathComponent(name)
            return (try? String(contentsOf: url, encoding: .utf8)).map { (url.path, $0) }
        }
    }

    // MARK: Editing

    private func editingRoot(source: URL, explicit: URL?) throws -> URL {
        let tree = SyntaxTree((try? String(contentsOf: source, encoding: .utf8)) ?? "")
        if StructuralEditing.isManaged(tree) {
            if let explicit, SourceGraph.canonical(explicit) != SourceGraph.canonical(source) {
                throw ToolFailure("This file owns a managed contract: pass it as the root so its contract is checked; see pondside://contract.")
            }
            return source
        }
        if let explicit { return explicit }
        if case .score(let root) = ProjectStructure.rootScore(in: project) { return root }
        guard StructuralEditing.measures(in: tree).isEmpty else {
            throw ToolFailure("Pass the root .ly path when editing a managed part so the complete contract can be checked; see pondside://contract.")
        }
        return source
    }

    /// A connected app owns unsaved buffers. A rejected or interrupted RPC
    /// must never fall back to a disk write that bypasses those buffers.
    private func applyViaApp(expected: [URL: ContentHash], replacements: [URL: String], root: URL?) throws -> Bool {
        guard let socket = appSocketPath, FileManager.default.fileExists(atPath: socket) else { return false }
        let documents = try RPCClient.call("app.documents", path: socket).array ?? []
        guard let document = documents.first(where: { doc in
            guard let score = doc["root"]?.string else { return false }
            if let root, root.standardizedFileURL.path == score { return true }
            let files = Set((doc["files"]?.array ?? []).compactMap(\.string))
            let folder = URL(fileURLWithPath: score).deletingLastPathComponent().path + "/"
            return replacements.keys.contains { files.contains($0.path) || $0.path.hasPrefix(folder) }
        }), let score = document["root"]?.string else { return false }
        let result = try RPCClient.call("document.applyEdit", [
            "path": .string(score),
            "expected": .object(Dictionary(uniqueKeysWithValues: expected.map { ($0.key.path, .string($0.value.description)) })),
            "replacements": .object(Dictionary(uniqueKeysWithValues: replacements.map { ($0.key.path, .string($0.value)) })),
        ], path: socket)
        guard result["applied"]?.bool == true else { throw ToolFailure("The app did not accept the edit. Refresh the context and retry; no disk fallback was attempted.") }
        return true
    }

    private func authorizeEdit(_ source: URL) throws {
        let ext = source.pathExtension.lowercased()
        let isScore = ext == "ly" || ext == "ily"
        let pondsideOwned = source.lastPathComponent == SCLexiconInclude.fileName
            || (source.lastPathComponent == "pondside.scd" && source.deletingLastPathComponent().lastPathComponent == "dependencies")
        switch role {
        case .graphics?:
            guard isScore else { throw ToolFailure("you edit the score's .ly/.ily files only; the patch agent changes the SuperCollider patch") }
        case .patch?:
            guard ext == "scd" else { throw ToolFailure("you edit the patch's .scd files only (the score agent changes .ly files; patch_note writes the doc)") }
        case nil:
            guard isScore || ext == "scd" else { throw ToolFailure("edit changes .ly, .ily and .scd files") }
        }
        guard !pondsideOwned else { throw ToolFailure("\(source.lastPathComponent) is Pondside's (rewritten by it): change the patch instead") }
        // Generated from the Lexicon and rebuilt on open: an edit here would be
        // lost, and a broken one breaks the whole score until then.
        guard !(source.lastPathComponent == "lexicon.ily" && (try? String(contentsOf: source, encoding: .utf8))?
                    .hasPrefix("% Generated by Pondside") == true) else {
            throw ToolFailure("lexicon.ily is Pondside's (generated from the Lexicon and rewritten by it): to change a graphic, adapt the entry with lexicon_propose (a draft in the project's Lexicon/drafts/) or change its params in the score")
        }
    }

    /// Prepare all files from their original snapshots, then validate and commit together.
    func prepareScoreEdits(_ args: JSONValue) throws -> (root: URL, replacements: [URL: String], revisions: [URL: ContentHash]) {
        guard role != .patch else { throw ToolFailure("edit_files edits score .ly/.ily files only; use edit for the patch") }
        guard let rootPath = args["root"]?.string,
              let files = args["files"]?.array, !files.isEmpty else {
            throw ToolFailure("Give root and a nonempty files array of {file, edits}.")
        }
        let root = SourceGraph.canonical(try path(["file": .string(rootPath)]))
        let graph = SourceGraph.load(root: root)
        let members = Set(graph.files.map { SourceGraph.canonical($0.url) })
        var replacements: [URL: String] = [:]
        var revisions: [URL: ContentHash] = [:]
        // Snapshot the entire graph: a concurrent change in an untouched voice
        // must also invalidate the contract preflight.
        for file in graph.files {
            revisions[SourceGraph.canonical(file.url)] = ContentHash(bytes: Data(file.tree.text.utf8))
        }
        for file in files {
            let source = SourceGraph.canonical(try path(file))
            guard members.contains(source) else { throw ToolFailure("Every edit_files target must belong to the root score's existing include graph.") }
            guard replacements[source] == nil else { throw ToolFailure("Each file must occur once; combine its hunks in one edits array.") }
            guard ["ly", "ily"].contains(source.pathExtension.lowercased()) else { throw ToolFailure("edit_files changes .ly/.ily files only.") }
            try authorizeEdit(source)
            guard let edits = file["edits"]?.array, !edits.isEmpty,
                  edits.allSatisfy({ $0["new"]?.string != nil }) else {
                throw ToolFailure("Each file needs nonempty edits, each with new text.")
            }
            let data = try Data(contentsOf: source)
            guard ContentHash(bytes: data) == revisions[source],
                  let text = String(data: data, encoding: .utf8) else {
                throw ToolFailure("The score changed while preparing edits, or is not UTF-8. Retry with fresh context.")
            }
            let changes = edits.map {
                FileEdit.Change(old: $0["old"]?.string, new: $0["new"]?.string ?? "",
                                fromLine: $0["from_line"]?.int, toLine: $0["to_line"]?.int)
            }
            replacements[source] = try FileEdit.apply(changes, to: text).0
        }
        try ScoreContract.validateEdits(replacements, root: root)
        return (root, replacements, revisions)
    }

    func editFiles(_ args: JSONValue) async throws -> String {
        let plan = try prepareScoreEdits(args)
        if try !applyViaApp(expected: plan.revisions, replacements: plan.replacements, root: plan.root) {
            try ProjectSourceTransaction.replace(expected: plan.revisions, replacements: plan.replacements)
        }
        let done = "Edited " + plan.replacements.keys.map(\.lastPathComponent).sorted().joined(separator: ", ") + "."
        if let result = await appCheck(plan.root) { return done + " check:\n" + result }
        return done + " check:\n" + (try await callTool("check", ["file": .string(plan.root.path)]))
    }

    /// The `edit` tool: applies the edits, then for a score file returns
    /// the app's engraving of it (check), for a patch file a pointer to
    /// patch_check.
    func edit(_ args: JSONValue) async throws -> String {
        let source = try path(args)
        try authorizeEdit(source)
        let ext = source.pathExtension.lowercased()
        let isScore = ext == "ly" || ext == "ily"
        let changes = (args["edits"]?.array ?? []).map { e in
            FileEdit.Change(old: e["old"]?.string, new: e["new"]?.string ?? "", fromLine: e["from_line"]?.int, toLine: e["to_line"]?.int)
        }
        let text = try String(contentsOf: source, encoding: .utf8)
        let (new, lines) = try FileEdit.guarded(changes, to: text, revision: args["expected_revision"]?.string)
        guard new != text else { return "Nothing changed: the new text is the same as the old." }
        let root = try args["root"]?.string.map { try path(["file": .string($0)]) }
        var revisions = [source.standardizedFileURL: ContentHash(text)]
        var replacements = [source.standardizedFileURL: new]
        if isScore {
            let target = try editingRoot(source: source, explicit: root)
            // Keep the snapshot from before validation, including dependencies.
            for file in SourceGraph.load(root: target).files where file.url.standardizedFileURL != source.standardizedFileURL {
                revisions[file.url.standardizedFileURL] = ContentHash(file.text)
            }
            try ScoreContract.validateEdit(source: source, text: new, root: target)
        }
        if !isScore {
            let scoreURL: URL?
            if let root { scoreURL = root }
            else if case .score(let score) = ProjectStructure.rootScore(in: project) { scoreURL = score }
            else { scoreURL = nil }
            if let scoreURL {
                let configured = (try? ProjectConfig.find(from: scoreURL))?.handlers
                let patch = PatchMigration.patchURL(score: scoreURL, configured: configured).standardizedFileURL
                let main = source.standardizedFileURL == patch ? new : try String(contentsOf: patch, encoding: .utf8)
                if patch != source.standardizedFileURL { revisions[patch] = ContentHash(main) }
                let normalized = PatchContract.consolidate(main, score: scoreURL.lastPathComponent)
                replacements[patch] = normalized
                for dependency in PatchMigration.dependencies(of: patch).map({ $0.standardizedFileURL })
                where revisions[dependency] == nil {
                    revisions[dependency] = ContentHash(bytes: try Data(contentsOf: dependency))
                }
                try PatchContract.validateProject(patch: patch, overrides: replacements)
            }
        }
        if try !applyViaApp(expected: revisions, replacements: replacements, root: root) {
            try ProjectSourceTransaction.replace(expected: revisions, replacements: replacements)
        }
        let range = lines.count > 1 ? "lines \(lines.lowerBound)–\(lines.upperBound)" : "line \(lines.lowerBound)"
        let done = "Edited \(source.lastPathComponent), \(range)."
        guard isScore else { return done + (Self.audioChecks ? " Call patch_check to hear it (renders the mix)." : " Call patch_check to run it (sclang only, seconds).") }
        if let fromApp = await appCheck(root ?? source) { return done + " check:\n" + fromApp }
        guard let target = root ?? (ext == "ly" ? source : nil) else {
            return done + " The app isn't open on this score: call check on the root .ly."
        }
        return done + " check:\n" + (try await callTool("check", ["file": .string(target.path)]))
    }

    // MARK: The patch agent

    /// The score's Pondside patch, or a failure that says how to make one.
    /// The folder whose pondside-discoveries.md a discovery tool means.
    func discoveryFolder(_ args: JSONValue) throws -> URL {
        guard args["file"]?.string != nil else { return project }
        return try path(args).deletingLastPathComponent()
    }

    func discoverySearch(_ args: JSONValue) throws -> String {
        let query = args["query"]?.string ?? ""
        let scope = args["scope"]?.string ?? "all"
        let limit = args["limit"]?.int ?? 5
        var entries: [(String, Discoveries.Entry)] = []
        if scope != "global" {
            entries += Discoveries.load(Discoveries.projectURL(folder: try discoveryFolder(args))).map { ("project", $0) }
        }
        if scope != "project" { entries += Discoveries.load(Discoveries.globalURL).map { ("global", $0) } }
        let hits = Discoveries.search(entries.map(\.1), query: query, limit: limit)
        guard !hits.isEmpty else {
            return entries.isEmpty ? "No discoveries recorded yet." : "No discoveries match; try other words."
        }
        return hits.map { h in
            let from = entries.first { $0.1 == h.entry }?.0 ?? "global"
            return "[\(from)] " + h.entry.markdown
        }.joined(separator: "\n")
    }

    func discoveryNote(_ args: JSONValue) throws -> String {
        guard let scope = (args["scope"]?.string).flatMap(Discoveries.Scope.init(rawValue:)) else {
            throw ToolFailure("scope is project or global")
        }
        let tags = (args["tags"]?.array ?? []).compactMap(\.string)
            + (args["tags"]?.string.map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } } ?? [])
        let entry = Discoveries.Entry(title: args["title"]?.string ?? "", role: args["role"]?.string ?? role?.rawValue ?? "any",
                                      tags: tags, text: args["text"]?.string ?? "")
        let url = scope == .global ? Discoveries.globalURL : Discoveries.projectURL(folder: try discoveryFolder(args))
        let result: Discoveries.WriteResult
        do { result = try Discoveries.write(entry, to: url, scope: scope) } catch { throw ToolFailure("\(error)") }
        let verb = result.removed ? "Removed" : result.replaced ? "Updated" : "Added"
        var reply = "\(verb) \"\(entry.title)\" in \(url.path)."
        if !result.similar.isEmpty {
            reply += " Close to: " + result.similar.map { "\"\($0)\"" }.joined(separator: ", ")
                + ". If it is the same discovery, merge them: rewrite one with both, and remove the other (empty text)."
        }
        return reply
    }

    func patchFile(for score: URL) throws -> URL {
        let config = try? ProjectConfig.find(from: score)
        guard let patch = PatchRender.patch(for: score, configured: config?.handlers) else {
            throw ToolFailure("\(score.lastPathComponent) has no Pondside patch (patch_audit, then patch_migrate, makes one)")
        }
        return patch
    }

    /// The score's cue sheet: the app's latest, else from a compile.
    func cueSheet(_ source: URL) async -> CueSheet? {
        if let sheet = try? RPCClient.call("document.cues", ["path": .string(source.path)]), sheet != .null,
           let data = try? JSONEncoder().encode(sheet), let decoded = try? JSONDecoder().decode(CueSheet.self, from: data) {
            return decoded
        }
        guard let lily = try? await lilypond(for: source), let log = try? await TimingDump.run(lily, source: source) else { return nil }
        return CueSheet(log: log, score: source.lastPathComponent)
    }

    /// `patch_context` for the score agent: what the electronics do, without
    /// what only the patch agent acts on (stale notes, the SuperCollider
    /// Lexicon, the patch's discoveries). The patch doc, tens of thousands of
    /// characters in a real piece, becomes `notes`: the overview and the
    /// notes on the cue and on what its handler touches.
    static func forScoreAgent(_ context: JSONValue) -> JSONValue {
        guard case var .object(object) = context else { return context }
        object["stale_notes"] = nil
        object["sc_lexicon"] = nil
        object["discoveries"] = nil
        if let doc = object["doc"]?.string {
            object["doc"] = nil
            let all = PatchDoc.notes(in: doc)
            var keys = [PatchDoc.overview]
            if let id = object["cue"]?["id"]?.string { keys.append("cue " + id) }
            keys += object["cue"]?["touches"]?.array?.compactMap { $0["item"]?.string } ?? []
            var notes: [String: JSONValue] = [:]
            for k in keys { if let n = all[k] { notes[k] = .string(n.text) } }
            if !notes.isEmpty { object["notes"] = .object(notes) }
        }
        if case let .array(cues)? = object["selected_cues"] { object["selected_cues"] = .array(cues.map(forScoreAgent)) }
        return .object(object)
    }

    func patchContext(_ args: JSONValue) async throws -> JSONValue {
        guard let f = args["file"]?.string else {
            do {
                return try RPCClient.call("document.patchContext", args["cue"].map { ["cue": $0] } ?? [:])
            } catch {
                throw ToolFailure("Pondside isn't running, so there is no selection: pass file (the score) and line, or cue")
            }
        }
        let source = try path(["file": .string(f)])
        var params: [String: JSONValue] = ["path": .string(source.path)]
        for k in ["line", "character", "cue"] { if let v = args[k] { params[k] = v } }
        if let app = try? RPCClient.call("document.patchContext", .object(params)) { return app }
        let patch = try patchFile(for: source)
        // The app isn't running: one compile gives the cues and the collections.
        var sheet: CueSheet?, collections: [Collections.Collection] = [], tempo: TempoMap?, timing: TimingLog?
        if let lily = try? await lilypond(for: source), let log = try? await TimingDump.run(lily, source: source) {
            sheet = CueSheet(log: log, score: source.lastPathComponent)
            collections = PatchContext.collections(in: log)
            tempo = TempoMap(log)
            timing = log
        }
        var point = PatchContext.Point(cue: args["cue"]?.string)
        var context: JSONValue?
        if let line = args["line"]?.int {
            let text = try String(contentsOf: source, encoding: .utf8)
            context = ScoreContext.describe(text: text, file: source.path, line: line, character: args["character"]?.int ?? 0)
            // When the engraving plays it: the source-counted bar and moment drift.
            let character = args["character"]?.int ?? 0
            let sounding = timing.flatMap { ScoreContext.sounding(in: $0, text: text, file: source.path, line: line, character: character) }
            point.bar = sounding?.bar ?? context?["bar"]?.int
            point.moment = sounding?.moment ?? context?["moment"]?.string.flatMap(Rational.init(parsing:))
            point.seconds = point.moment.flatMap { m in tempo?.seconds(at: m) }
        }
        return PatchContext.describe(score: source, patch: patch, sheet: sheet, at: point, collections: collections, scoreContext: context,
                                     lexicon: SCLexicon.load(project: source.deletingLastPathComponent()))
    }

    /// Renders the mix; reports errors, the cue window's levels before and
    /// after, and the notes the change made stale.
    /// `patch_check`: the patch's code run in sclang only (no audio; see
    /// `PatchRender.runCode`) up to the end of the cue's window, or through
    /// the whole piece without a cue. Reports the errors, what the patch
    /// posted (placed under the cue it was posted in), and the server
    /// activity per SynthDef in the window (`PatchActivity`). The app
    /// renders the mix when the request ends. With
    /// PONDSIDE_AGENT_AUDIO_CHECKS=1, the earlier audio check instead.
    func patchCheck(_ args: JSONValue) async throws -> String {
        if Self.audioChecks { return try await audioPatchCheck(args) }
        let source = try path(args)
        let patch = try patchFile(for: source)
        try PatchContract.validateProject(patch: patch)
        let config = try? ProjectConfig.find(from: source)
        let wav = HandlerSync.Layout.mockup(score: source)
        guard FileManager.default.fileExists(atPath: wav.path) else { return "No mockup yet (\(wav.lastPathComponent)): the app writes it after an engraving." }
        guard let sclang = SuperColliderToolchain.findSclang(configured: config?.sclang?.path) else { return "SuperCollider isn't installed." }
        let sheet = await cueSheet(source)
        var window: (name: String, from: Double, to: Double)?
        if let cue = args["cue"]?.string, let sheet {
            guard let i = sheet.cues.firstIndex(where: { $0.name == cue || $0.id == cue }) else {
                throw ToolFailure("no cue \(cue); the score's cues: \(sheet.cues.map(\.name).joined(separator: " "))")
            }
            let end = i + 1 < sheet.cues.count ? sheet.cues[i + 1].seconds : sheet.cues[i].seconds + 30
            window = (sheet.cues[i].name, sheet.cues[i].seconds, end)
        }
        let marks = (sheet?.cues ?? []).map { (seconds: $0.seconds, line: Posts.markPrefix + String(format: "cue %@ · %.2f s", $0.name, $0.seconds)) }
        let run: PatchRender.CodeRun
        do {
            run = try await PatchRender.runCode(sclang: sclang, patch: patch, wav: wav, until: window?.to, marks: marks)
        } catch {
            return "The patch's code didn't run. \(error)"
        }
        var report = window.map { String(format: "Ran the patch's code in sclang to the end of cue %@'s window (%.2f s); no audio rendered.", $0.name, $0.to) }
            ?? "Ran the patch's code in sclang through the piece; no audio rendered."
        report += run.problems.isEmpty ? " No errors." : " Errors (each stopped its cue or block):\n" + run.problems.joined(separator: "\n")
        if !run.posts.isEmpty { report += "\n" + run.posts.describe() }
        let span = window.map { ($0.from, $0.to) } ?? (0, run.activity.messages.last?.time ?? 0)
        report += "\n" + run.activity.summary(from: span.0, to: span.1)
        if let doc = try? PatchDoc.update(patch: patch), !doc.stale.isEmpty {
            report += "\nStale notes, rewrite them with patch_note: " + doc.stale.joined(separator: ", ")
        }
        report += "\nThe app renders the mix when the request ends; don't render it yourself."
        return report
    }

    /// A graphic on its own staff over `bars` bars, engraved to SVG.
    func preview(_ args: JSONValue) async throws -> String {
        guard let id = args["id"]?.string else { throw ToolFailure("missing id") }
        let lex = lexicon()
        guard lex.entries[id] != nil else { throw ToolFailure("no Lexicon entry \(id)") }
        let bars = max(1, min(32, args["bars"]?.int ?? 4))
        let params = args["params"]?.string ?? "()"
        let dir = args["out"]?.string.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("pondside-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(lex.includeFile(for: [id]).utf8).write(to: dir.appendingPathComponent("lexicon.ily"), options: .atomic)
        guard let entry = lex.entries[id]?.entry else { throw ToolFailure("no Lexicon entry \(id)") }
        let score = GraphicEdit.previewSource(entry: entry, params: params, bars: bars, music: args["music"]?.string)
        let file = dir.appendingPathComponent("preview.ly")
        try Data(score.utf8).write(to: file, options: .atomic)
        let lily = try await lilypond(for: file)
        let result = try await LilyPondEngraver(installation: lily).engrave(file, purpose: .export(.svg), outputDirectory: dir.appendingPathComponent("svg"))
        let problems = result.diagnostics.filter { $0.severity != .warning || $0.file?.hasSuffix("preview.ly") == true }
            .map { "\($0.severity.rawValue) \($0.line.map(String.init) ?? "?"): \($0.message)" }
        guard result.succeeded else { throw ToolFailure("preview failed:\n" + problems.joined(separator: "\n")) }
        return JSONValue.object(["svg": .array(result.outputFiles.map { .string($0.path) }),
                                 "source": .string(file.path),
                                 "diagnostics": .array(problems.map { .string($0) })]).jsonString(pretty: true)
    }
}

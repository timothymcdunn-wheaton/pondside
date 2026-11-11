import Foundation
import PondsideCore

/// Checkpoints of a score's files, so no edit is ever lost, without
/// touching the user's own git repository (DESIGN.md, Appendix A.5).
///
/// A separate git repository per score, kept outside the project (its
/// `GIT_DIR` under the app's support folder, its work tree the score's
/// folder), records authored project text (including the patch), excluding
/// generated files, binaries and app configuration. The user's repo,
/// index and folder are never written; deleting the history loses nothing
/// but the checkpoints.
public struct ShadowHistory: Sendable {
    public static var defaultRoot: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Pondside/History", isDirectory: true)
    }

    public let gitDir: URL
    public let workTree: URL
    public let git: String

    /// `root`: where histories live (e.g. ~/Library/Application Support/Pondside/History).
    public init(score: URL, root: URL, git: String = ShadowHistory.findGit() ?? "/usr/bin/git") {
        workTree = score.deletingLastPathComponent().standardizedFileURL
        gitDir = root.appendingPathComponent(ContentHash(workTree.path).description + ".git", isDirectory: true)
        self.git = git
    }

    public static func findGit() -> String? {
        ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/usr/bin/git"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// A git that actually runs, or nil. On macOS `/usr/bin/git` exists on
    /// every Mac but is only a stub until the Command Line Tools or Xcode are
    /// installed; run then, it shows Apple's install dialog and fails. So the
    /// stub is used only when a developer directory with a real git exists,
    /// and any candidate must answer `git --version`. Blocking: call it off
    /// the main thread.
    public static func workingGit() -> String? {
        for path in ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/usr/bin/git"]
        where FileManager.default.isExecutableFile(atPath: path) {
            #if os(macOS)
            if path == "/usr/bin/git" {
                guard let dir = try? ProcessRunner.runBlocking("/usr/bin/xcode-select", ["-p"]), dir.status == 0 else { continue }
                let developer = dir.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                guard FileManager.default.isExecutableFile(atPath: developer + "/usr/bin/git") else { continue }
            }
            #endif
            if let out = try? ProcessRunner.runBlocking(path, ["--version"]), out.status == 0 { return path }
        }
        return nil
    }

    public struct Checkpoint: Sendable, Hashable {
        public var revision: String
        public var date: String
        public var message: String
    }

    private func run(_ args: [String]) async throws -> ProcessOutput {
        try await ProcessRunner.run(git, ["--git-dir=\(gitDir.path)", "--work-tree=\(workTree.path)"] + args,
                                    currentDirectory: workTree.path,
                                    environment: ["GIT_AUTHOR_NAME": "Pondside", "GIT_AUTHOR_EMAIL": "history@pondside.local",
                                                  "GIT_COMMITTER_NAME": "Pondside", "GIT_COMMITTER_EMAIL": "history@pondside.local",
                                                  "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"])
    }

    /// Records `files` (paths inside the score's folder) if any changed.
    /// Returns whether a checkpoint was made.
    @discardableResult
    public func checkpoint(_ files: [URL], message: String = "checkpoint") async throws -> Bool {
        try await HistoryCheckpointQueue.shared.perform(key: gitDir) {
            try await self.recordFiles(files, message: message)
        }
    }

    private func recordFiles(_ files: [URL], message: String) async throws -> Bool {
        if !FileManager.default.fileExists(atPath: gitDir.path) {
            try FileManager.default.createDirectory(at: gitDir.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try await run(["init", "--quiet"])
        }
        let inside = files.map(\.standardizedFileURL.path).filter { $0.hasPrefix(workTree.path + "/") }
            .map { String($0.dropFirst(workTree.path.count + 1)) }
        guard !inside.isEmpty else { return false }
        _ = try await run(["add", "--"] + inside)
        let status = try await run(["status", "--porcelain", "--untracked-files=no", "--"] + inside)
        guard !status.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let commit = try await run(["commit", "--quiet", "-m", message, "--"] + inside)
        return commit.status == 0
    }

    /// Snapshot all authored text, including additions, deletions and renames.
    /// Previously tracked generated files are removed from new snapshots only.
    @discardableResult
    public func checkpointProject(message: String = "checkpoint") async throws -> Bool {
        try await HistoryCheckpointQueue.shared.perform(key: gitDir) {
            try await self.recordProject(message: message)
        }
    }

    private func recordProject(message: String) async throws -> Bool {
        let files = try ProjectHistoryFiles.files(in: workTree)
        if !FileManager.default.fileExists(atPath: gitDir.path) {
            try FileManager.default.createDirectory(at: gitDir.deletingLastPathComponent(), withIntermediateDirectories: true)
            let initialized = try await run(["init", "--quiet"])
            guard initialized.status == 0 else { throw Failure(initialized.stderrString) }
        }
        let tracked = try await run(["ls-files", "-z"])
        guard tracked.status == 0 else { throw Failure(tracked.stderrString) }
        let paths = try files.map { try relativePath($0) }
        let included = Set(paths)
        let removed = tracked.stdoutString.split(separator: "\0").map(String.init).filter { !included.contains($0) }
        if !removed.isEmpty {
            let removedResult = try await run(["--literal-pathspecs", "rm", "--cached", "--quiet", "--ignore-unmatch", "--"] + removed)
            guard removedResult.status == 0 else { throw Failure(removedResult.stderrString) }
        }
        if !paths.isEmpty {
            let added = try await run(["--literal-pathspecs", "add", "--force", "--"] + paths)
            guard added.status == 0 else { throw Failure(added.stderrString) }
        }
        let status = try await run(["diff", "--cached", "--quiet", "--exit-code"])
        guard status.status != 0 else { return false }
        guard status.status == 1 else { throw Failure(status.stderrString) }
        let commit = try await run(["commit", "--quiet", "-m", message])
        guard commit.status == 0 else { throw Failure(commit.stderrString) }
        return true
    }

    /// Newest first.
    public func checkpoints(limit: Int = 100) async throws -> [Checkpoint] {
        guard FileManager.default.fileExists(atPath: gitDir.path) else { return [] }
        let out = try await run(["log", "-n", String(limit), "--format=%h\t%ci\t%s"])
        return out.stdoutString.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", maxSplits: 2).map(String.init)
            return f.count == 3 ? Checkpoint(revision: f[0], date: f[1], message: f[2]) : nil
        }
    }

    /// Resolve in the shadow repository, never in the user's repository.
    public func resolveRevision(_ revision: String) async throws -> String {
        guard FileManager.default.fileExists(atPath: gitDir.path) else {
            throw Failure("No checkpoints yet: Pondside makes them as you edit.")
        }
        let out = try await run(["rev-parse", "--verify", "--end-of-options", "\(revision)^{commit}"])
        guard out.status == 0 else { throw Failure("no checkpoint \(revision)") }
        return out.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func relativePath(_ file: URL) throws -> String {
        let path = file.standardizedFileURL.path
        guard path.hasPrefix(workTree.path + "/") else { throw Failure("history files must be inside the score's folder") }
        return String(path.dropFirst(workTree.path.count + 1))
    }

    /// Files stored at a checkpoint, including ones no longer on disk.
    public func files(at revision: String) async throws -> [String] {
        let commit = try await resolveRevision(revision)
        let out = try await run(["ls-tree", "-r", "-z", "--name-only", commit, "--"])
        guard out.status == 0 else { throw Failure("could not list files at \(revision)") }
        return out.stdoutString.split(separator: "\0").map(String.init)
    }

    /// The text of `file` at `revision`; the file need not still exist.
    public func text(of file: URL, at revision: String) async throws -> String {
        let path = try relativePath(file)
        let commit = try await resolveRevision(revision)
        let out = try await run(["show", "\(commit):\(path)"])
        guard out.status == 0 else { throw Failure("no \(path) at \(revision)") }
        if out.stdout.starts(with: [0xff, 0xfe]) || out.stdout.starts(with: [0xfe, 0xff]),
           let text = String(data: out.stdout, encoding: .utf16) { return text }
        return out.stdoutString
    }

    /// A unified diff between checkpoints, or from one to files on disk.
    /// Only files already tracked by Pondside's history participate.
    public func diff(from revision: String, to other: String? = nil, file: URL? = nil) async throws -> String {
        let commit = try await resolveRevision(revision)
        var args = ["--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "--no-color", commit]
        if let other { args.append(try await resolveRevision(other)) }
        args.append("--")
        if let file { args.append(try relativePath(file)) }
        let out = try await run(args)
        guard out.status == 0 else { throw Failure("could not compare checkpoint \(revision)") }
        return out.stdoutString
    }

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
        init(_ d: String) { description = d }
    }
}

/// Debounces may cancel while a Git commit is running. Each snapshot finishes
/// before the next writer starts, even when its original caller is cancelled.
private actor HistoryCheckpointQueue {
    static let shared = HistoryCheckpointQueue()
    private var pending: [URL: Task<Bool, Error>] = [:]

    func perform(key: URL, operation: @escaping @Sendable () async throws -> Bool) async throws -> Bool {
        let previous = pending[key]
        let task = Task {
            _ = try? await previous?.value
            return try await operation()
        }
        pending[key] = task
        return try await task.value
    }
}

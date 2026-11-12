import Foundation
import PondsideCore

/// Cooperating Pondside writers share short, nonblocking per-file locks.
/// External editors need not honor them, so revisions are checked as well.
public enum FileRevisionGuard {
    public static func withLocks<T>(for files: [URL], _ body: () throws -> T) throws -> T {
        // Harnesses may override TMPDIR; all processes for this user must
        // still meet at the same lock path.
        let root = URL(fileURLWithPath: "/tmp/pondside-edit-locks-\(getuid())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var descriptors: [Int32] = []
        defer { for fd in descriptors.reversed() { _ = flock(fd, LOCK_UN); close(fd) } }
        for path in Set(files.map { $0.resolvingSymlinksInPath().standardizedFileURL.path }).sorted() {
            let lock = root.appendingPathComponent(ContentHash(path).description)
            let fd = open(lock.path, O_CREAT | O_RDWR, mode_t(0o600))
            guard fd >= 0 else { throw ProjectSourceTransaction.Failure("Could not protect this file while saving.") }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                throw ProjectSourceTransaction.Failure("Another edit is saving \((path as NSString).lastPathComponent). Retry against the latest text.")
            }
            descriptors.append(fd)
        }
        return try body()
    }

    /// A nil revision means a new file, which must still not exist.
    public static func write(_ text: String, to file: URL, expected: ContentHash?) throws {
        try withLocks(for: [file]) {
            if let expected {
                let current = try Data(contentsOf: file)
                guard ContentHash(bytes: current) == expected else {
                    throw ProjectSourceTransaction.Failure("\(file.lastPathComponent) changed on disk. Resolve the conflict before saving.")
                }
                try Data(text.utf8).write(to: file, options: .atomic)
            } else {
                try Data(text.utf8).write(to: file, options: .withoutOverwriting)
            }
        }
    }
}

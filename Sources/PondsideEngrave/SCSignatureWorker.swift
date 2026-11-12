import Foundation
import PondsideCore

/// Serial background work: neither source scanning nor dependency I/O runs
/// on the editor's typing/selection path. Changed modules alone are indexed.
public actor SCSignatureWorker {
    public init() {}
    private struct Module {
        var modified: Date?
        var size: Int?
        var functions: [String: SCClassLibrary.Method]
    }
    private var modules: [URL: Module] = [:]

    /// Project source files, excluding hidden tooling, packages and symlinks.
    public nonisolated static func projectFiles(near score: URL) -> [URL] {
        guard let entries = FileManager.default.enumerator(at: score.deletingLastPathComponent(),
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        return entries.compactMap { item -> URL? in
            guard let url = item as? URL, url.pathExtension.lowercased() == "scd",
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return url
        }.sorted { $0.path < $1.path }
    }

    public func signature(text: String, caret: Int, library: SCClassLibrary, score: URL?, file: URL?) -> String? {
        var functions: [String: SCClassLibrary.Method] = [:]
        var ambiguous: Set<String> = []
        let files = score.map { Self.projectFiles(near: $0) } ?? []
        let urls = Set(files.map(\.standardizedFileURL))
        modules = modules.filter { urls.contains($0.key) }
        for url in urls where url != file?.standardizedFileURL {
            if Task.isCancelled { return nil }
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { continue }
            let modified = values.contentModificationDate
            let size = values.fileSize
            if modules[url] == nil || modules[url]?.modified != modified || modules[url]?.size != size {
                guard let source = try? String(contentsOf: url, encoding: .utf8) else {
                    modules.removeValue(forKey: url)
                    continue
                }
                modules[url] = Module(modified: modified, size: size,
                                      functions: SCCompletion.environmentFunctions(in: source))
            }
            for (name, method) in modules[url]?.functions ?? [:] {
                if functions[name] != nil { ambiguous.insert(name) }
                functions[name] = method
            }
        }
        // Source cannot establish evaluation order between conflicting exports.
        for name in ambiguous { functions.removeValue(forKey: name) }
        guard !Task.isCancelled else { return nil }
        return SCCompletion.signature(text, caret: caret, library: library, functions: functions)?.display
    }
}

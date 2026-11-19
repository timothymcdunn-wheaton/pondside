import Foundation
import PondsideCore
import PondsideTiming

/// The SuperCollider extensions a performance app needs: the packages that
/// define the classes its patch uses (sc3-plugins' JoshUGens for
/// `PV_Freeze`, VSTPlugin, a quark…), with their server plugins. They are
/// copied into the app, not installed into the performer's Extensions: the
/// app runs the versions it was tested with, and the performer's own
/// extensions can't clash with them (the player compiles only its own class
/// library and these, and points scsynth at its own plugins and these).
public enum PerformanceExtensions {
    public struct Package: Hashable, Sendable {
        /// A folder (or a lone `.sc` file) in one of the roots.
        public var source: URL
        /// Where it goes under the app's `Extensions`: its path in its root
        /// (`SC3plugins/JoshUGens`), so two packages never collide.
        public var name: String
    }

    /// Where SuperCollider finds extensions on this Mac: the user's and the
    /// system's Extensions, then the include paths of the user's
    /// sclang_conf.yaml (installed quarks).
    public static func roots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let support = home.appendingPathComponent("Library/Application Support/SuperCollider")
        var roots = [support.appendingPathComponent("Extensions"),
                     URL(fileURLWithPath: "/Library/Application Support/SuperCollider/Extensions")]
        if let text = try? String(contentsOf: support.appendingPathComponent("sclang_conf.yaml"), encoding: .utf8) {
            roots += includePaths(inConfig: text).map { URL(fileURLWithPath: $0) }
        }
        var seen = Set<String>()
        return roots.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// The `includePaths:` entries of a sclang_conf.yaml.
    static func includePaths(inConfig text: String) -> [String] {
        var paths: [String] = [], inside = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            // A top-level key ends the list before it.
            if !raw.hasPrefix(" "), !raw.hasPrefix("-"), !line.isEmpty {
                inside = line.hasPrefix("includePaths:")
                continue
            }
            guard inside, line.hasPrefix("- ") else { continue }
            var path = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if path.count >= 2, path.first == "'", path.last == "'" {
                path = String(path.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
            } else if path.count >= 2, path.first == "\"", path.last == "\"" {
                path = String(path.dropFirst().dropLast())
            }
            paths.append(path)
        }
        return paths
    }

    /// Classes a file defines (`Name : Super {` or `Name {` at the top
    /// level); class extensions (`+ Name {`) define nothing.
    static func definedClasses(in text: String) -> [String] {
        let tokens = SCLexer.tokenize(text).filter { $0.kind != .whitespace && $0.kind != .comment }
        let utf16 = Array(text.utf16)
        func string(_ t: SCToken) -> String { String(decoding: utf16[t.range], as: UTF16.self) }
        var out: [String] = [], depth = 0
        for (i, t) in tokens.enumerated() {
            switch t.kind {
            case .openBrace: depth += 1
            case .closeBrace: depth = max(0, depth - 1)
            case .className where depth == 0:
                // `+ Name {` extends a class; `Sub : Name {` names its superclass.
                if i > 0, tokens[i - 1].kind == .punctuation, ["+", ":"].contains(string(tokens[i - 1])) { continue }
                guard i + 1 < tokens.count else { continue }
                let next = tokens[i + 1]
                if next.kind == .openBrace || (next.kind == .punctuation && string(next) == ":")
                    || next.kind == .openBracket { out.append(string(t)) }
            default: break
            }
        }
        return out
    }

    /// Every class name a file mentions.
    static func referencedClasses(in text: String) -> Set<String> {
        let utf16 = Array(text.utf16)
        return Set(SCLexer.tokenize(text).filter { $0.kind == .className }.map { String(decoding: utf16[$0.range], as: UTF16.self) })
    }

    /// The package a class file belongs to: the folder holding its
    /// `classes` folder (VSTPlugin/classes/…, SC3plugins/JoshUGens/classes/…),
    /// else its own folder (SC3plugins/DEINDUGens/RMS.sc). A file directly
    /// in an Extensions folder is its own package; one directly in a quark's
    /// include path takes the whole quark.
    static func package(of file: URL, root: URL, isExtensionsFolder: Bool) -> Package {
        let rootPath = root.standardizedFileURL.path
        let parent = file.deletingLastPathComponent().standardizedFileURL.path
        let relative = parent == rootPath ? [] : String(parent.dropFirst(rootPath.count + 1)).split(separator: "/").map(String.init)
        let components = relative.firstIndex { $0.lowercased() == "classes" }.map { Array(relative[..<$0]) } ?? relative
        if components.isEmpty {
            return isExtensionsFolder ? Package(source: file, name: file.lastPathComponent)
                                      : Package(source: root, name: root.lastPathComponent)
        }
        let source = components.reduce(root) { $0.appendingPathComponent($1) }
        return Package(source: source, name: ((isExtensionsFolder ? [] : [root.lastPathComponent]) + components).joined(separator: "/"))
    }

    /// The packages `files` (the patch and what it loads) need, following
    /// classes those packages use in turn. A class SuperCollider's own
    /// library (`core`) defines needs nothing; the first root defining a
    /// class wins, as in sclang.
    public static func packages(for files: [URL], roots: [URL], core: URL?) -> [Package] {
        let fm = FileManager.default
        func classFiles(in folder: URL) -> [URL] {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory) else { return [] }
            if !isDirectory.boolValue { return folder.pathExtension == "sc" ? [folder] : [] }
            guard let e = fm.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
            var out: [URL] = []
            for case let url as URL in e {
                if url.lastPathComponent.hasPrefix("._") { continue }
                if ["helpsource", "help"].contains(url.lastPathComponent.lowercased()) { e.skipDescendants(); continue }
                if url.pathExtension == "sc" { out.append(url) }
            }
            return out
        }
        func text(_ url: URL) -> String? {
            (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
        }
        let coreClasses = Set(core.map(classFiles(in:))?.flatMap { text($0).map(definedClasses(in:)) ?? [] } ?? [])
        var owner: [String: Package] = [:]
        var filesOf: [Package: [URL]] = [:]
        for root in roots {
            // An Extensions folder holds packages; a quark's include path is one.
            let isExtensions = root.lastPathComponent == "Extensions"
            for file in classFiles(in: root) {
                let package = package(of: file, root: root, isExtensionsFolder: isExtensions)
                filesOf[package, default: []].append(file)
                for name in text(file).map(definedClasses(in:)) ?? [] where !coreClasses.contains(name) && owner[name] == nil {
                    owner[name] = package
                }
            }
        }
        var chosen: [Package] = [], seen = Set<Package>()
        var pending = files.compactMap(text).map(referencedClasses(in:)).reduce(into: Set<String>()) { $0.formUnion($1) }
        // A chosen package's own classes answer its own references: sc3-plugins
        // defines RMEQ in JoshUGens and again in RMEQSuiteUGens.
        var provided = Set<String>()
        while let name = pending.popFirst() {
            guard !provided.contains(name), let package = owner[name], seen.insert(package).inserted else { continue }
            chosen.append(package)
            let texts = (filesOf[package] ?? []).compactMap(text)
            for t in texts { provided.formUnion(definedClasses(in: t)) }
            for t in texts { pending.formUnion(referencedClasses(in: t).subtracting(provided)) }
        }
        return chosen.sorted { $0.name < $1.name }
    }

    /// Copies each package into `destination` (the app's `Extensions`):
    /// classes, plugins and licences; not help, examples or supernova
    /// builds (the app runs scsynth).
    public static func copy(_ packages: [Package], to destination: URL) throws {
        let fm = FileManager.default
        func skipped(_ url: URL) -> Bool {
            let name = url.lastPathComponent, lower = name.lowercased()
            return name.hasPrefix(".") || ["helpsource", "help", "examples", "doc", "docs"].contains(lower)
                || ["schelp", "html"].contains(url.pathExtension.lowercased()) || lower.hasSuffix("_supernova.scx")
        }
        for package in packages {
            let target = destination.appendingPathComponent(package.name)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            var isDirectory: ObjCBool = false
            _ = fm.fileExists(atPath: package.source.path, isDirectory: &isDirectory)
            guard isDirectory.boolValue else { try fm.copyItem(at: package.source, to: target); continue }
            guard let e = fm.enumerator(at: package.source, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { continue }
            let base = package.source.standardizedFileURL.path
            for case let url as URL in e {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey])
                // Only a folder's contents can be skipped: skipping after a
                // file (`._classes`) would skip the folder beside it.
                if skipped(url) { if values.isDirectory == true { e.skipDescendants() }; continue }
                guard values.isSymbolicLink != true else {
                    throw PatchContract.Failure("Replace the symbolic link in the SuperCollider extension before deploying: \(url.path)")
                }
                guard values.isRegularFile == true else { continue }
                let relative = String(url.standardizedFileURL.path.dropFirst(base.count + 1))
                let file = target.appendingPathComponent(relative)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: url, to: file)
            }
        }
    }
}

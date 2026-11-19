import Foundation
import XCTest
import PondsideCore
@testable import PondsideBridge

/// Deploy Patch copies the SuperCollider extensions a patch uses into the
/// performance app (docs/SUPERCOLLIDER.md, "General requests and deployment").
final class PerformanceExtensionsTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("pondside-extensions-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func write(_ text: String, _ path: String) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func testDefinitionsAreTopLevelClassesNotExtensionsOrSuperclasses() {
        XCTAssertEqual(PerformanceExtensions.definedClasses(in: "Sub : Base { *ar { ^Other.ar } }\n+ Base { foo {} }\nPlain {}"),
                       ["Sub", "Plain"])
    }

    /// sclang ends `//` at a CR too: old class files end lines with CR
    /// alone, and a comment must not swallow the code after it.
    func testALineCommentEndsAtACarriageReturn() {
        let text = "// a comment {\rFoo : UGen {}\r"
        XCTAssertEqual(PerformanceExtensions.definedClasses(in: text), ["Foo"])
        XCTAssertEqual(SCLexer.tokenize(text).first.map { $0.range }, 0..<14)
    }

    func testIncludePathsOfTheUsersConfig() {
        let config = "includePaths:\n    - /Users/me/quarks/Foo\n    - '/Users/me/it''s'\nexcludePaths:\n    - /nope\npostInlineWarnings: false\n"
        XCTAssertEqual(PerformanceExtensions.includePaths(inConfig: config), ["/Users/me/quarks/Foo", "/Users/me/it's"])
    }

    func testThePatchsPackagesAndWhatTheyUseAreFoundAndCopied() throws {
        try write("UGen {}\nSinOsc : UGen {}\n", "core/Core.sc")
        try write("Foo : UGen { *ar { ^Bar.ar + SinOsc.ar } }\n", "Extensions/Pack/classes/Foo.sc")
        try write("binary", "Extensions/Pack/Foo.scx")
        try write("binary", "Extensions/Pack/Foo_supernova.scx")
        try write("help", "Extensions/Pack/HelpSource/Classes/Foo.schelp")
        try write("junk", "Extensions/Pack/._classes")
        try write("GPL", "Extensions/Pack/LICENSE.txt")
        try write("// uses {\rBar : UGen {}\r", "Extensions/Collection/Lib/Bar.sc")
        try write("Baz {}\n", "Extensions/Other/Baz.sc")
        try write("Loose {}\n", "Extensions/Loose.sc")
        try write("SynthDef(\\x, { Out.ar(0, Foo.ar + SinOsc.ar) }); // Baz, in a comment\n", "patch.scd")

        let packages = PerformanceExtensions.packages(for: [folder.appendingPathComponent("patch.scd")],
                                                      roots: [folder.appendingPathComponent("Extensions")],
                                                      core: folder.appendingPathComponent("core"))
        XCTAssertEqual(packages.map(\.name), ["Collection/Lib", "Pack"])

        let out = folder.appendingPathComponent("App/Extensions")
        try PerformanceExtensions.copy(packages, to: out)
        let files = try FileManager.default.subpathsOfDirectory(atPath: out.path).filter {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: out.appendingPathComponent($0).path, isDirectory: &isDirectory)
            return !isDirectory.boolValue
        }
        XCTAssertEqual(files.sorted(), ["Collection/Lib/Bar.sc", "Pack/Foo.scx", "Pack/LICENSE.txt", "Pack/classes/Foo.sc"])
    }

    func testALooseClassFileIsItsOwnPackageAndAQuarkIsWhole() throws {
        try write("Loose {}\n", "Extensions/Loose.sc")
        try write("Q {}\n", "quarks/Quarky/Q.sc")
        try write("Loose.new; Q.new;\n", "patch.scd")
        let packages = PerformanceExtensions.packages(
            for: [folder.appendingPathComponent("patch.scd")],
            roots: [folder.appendingPathComponent("Extensions"), folder.appendingPathComponent("quarks/Quarky")],
            core: nil)
        XCTAssertEqual(packages.map(\.name), ["Loose.sc", "Quarky"])
    }
}

import XCTest
@testable import PondsideBridge

final class AppUpdateTests: XCTestCase {
    private func release(tag: String, assets: [String], prerelease: Bool = false) -> Data {
        let list = assets.map {
            #"{"name":"\#($0)","browser_download_url":"https://example.com/\#($0)","size":42,"digest":"sha256:\#(String(repeating: "AB", count: 32))"}"#
        }.joined(separator: ",")
        return Data(#"{"tag_name":"\#(tag)","name":"Pondside \#(tag)","body":"notes","prerelease":\#(prerelease),"draft":false,"html_url":"https://example.com/r","assets":[\#(list)]}"#.utf8)
    }

    func testVersionOrder() {
        XCTAssertTrue(AppUpdate.isVersion("0.2", newerThan: "0.1"))
        XCTAssertTrue(AppUpdate.isVersion("0.10", newerThan: "0.9"))
        XCTAssertTrue(AppUpdate.isVersion("1.0.1", newerThan: "1"))
        XCTAssertFalse(AppUpdate.isVersion("1.0", newerThan: "1"))
        XCTAssertFalse(AppUpdate.isVersion("0.1", newerThan: "0.2"))
        XCTAssertFalse(AppUpdate.isVersion("1.2-beta", newerThan: "1.2"))
        XCTAssertFalse(AppUpdate.isVersion("garbage", newerThan: "0.1"))
    }

    func testPicksThePackageForThisMac() throws {
        let json = release(tag: "v0.2", assets: ["Pondside-0.2-x86_64.pkg", "Pondside-0.2-arm64.pkg"])
        let r = try XCTUnwrap(AppUpdate.newerRelease(in: json, than: "0.1", arch: "arm64"))
        XCTAssertEqual(r.version, "0.2")
        XCTAssertEqual(r.packageName, "Pondside-0.2-arm64.pkg")
        XCTAssertEqual(r.sha256, String(repeating: "ab", count: 32))
        XCTAssertEqual(r.packageSize, 42)
    }

    func testNothingWhenCurrentOrUnsuitable() {
        XCTAssertNil(AppUpdate.newerRelease(in: release(tag: "v0.1", assets: ["Pondside-0.1-arm64.pkg"]), than: "0.1", arch: "arm64"))
        XCTAssertNil(AppUpdate.newerRelease(in: release(tag: "v0.2", assets: ["Pondside-0.2-x86_64.pkg"]), than: "0.1", arch: "arm64"))
        XCTAssertNil(AppUpdate.newerRelease(in: release(tag: "v0.2", assets: ["Pondside-0.2-arm64.pkg"], prerelease: true), than: "0.1", arch: "arm64"))
        XCTAssertNil(AppUpdate.newerRelease(in: Data("{}".utf8), than: "0.1", arch: "arm64"))
    }

    func testInstallScriptKeepsOptionalChoices() {
        let script = AppUpdate.installScript
        for id in AppUpdate.skippedChoices { XCTAssertTrue(script.contains("choice \(id) 0"), id) }
        XCTAssertTrue(script.contains("-applyChoiceChangesXML"))
        XCTAssertTrue(script.contains("shasum -a 256 -c"))
    }
}

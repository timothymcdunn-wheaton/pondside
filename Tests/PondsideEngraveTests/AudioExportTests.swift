import XCTest
@testable import PondsideEngrave

final class AudioExportTests: XCTestCase {
    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// A second of a 440 Hz sine, stereo, 48 kHz.
    private func tone(_ url: URL, int24: Bool) throws {
        let rate = 48_000
        var samples: [Float] = []
        for i in 0..<rate {
            let v = Float(0.5 * sin(2 * Double.pi * 440 * Double(i) / Double(rate)))
            samples += [v, v]
        }
        try MixAudio.write(url, channels: 2, rate: rate, samples: samples, int24: int24)
    }

    func testWAVExportCopiesAndReplaces() async throws {
        let dir = try scratch()
        let src = dir.appendingPathComponent("score.mix.wav")
        try tone(src, int24: false)
        let dest = dir.appendingPathComponent("out.wav")
        try Data("old".utf8).write(to: dest)
        try await AudioExport.export(src, to: dest, format: .wav, encoder: nil)
        XCTAssertEqual(try Data(contentsOf: dest), try Data(contentsOf: src))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".") }
        XCTAssertEqual(leftovers, [])
    }

    func testMissingSourceAndMissingEncoderFail() async throws {
        let dir = try scratch()
        let src = dir.appendingPathComponent("score.wav")
        do {
            try await AudioExport.export(src, to: dir.appendingPathComponent("a.wav"), format: .wav, encoder: nil)
            XCTFail("exported a file that doesn't exist")
        } catch let e as AudioExport.Failure { XCTAssertTrue(e.description.contains("hasn't rendered")) }
        try tone(src, int24: true)
        do {
            try await AudioExport.export(src, to: dir.appendingPathComponent("a.mp3"), format: .mp3, encoder: nil)
            XCTFail("encoded MP3 with no encoder")
        } catch let e as AudioExport.Failure { XCTAssertTrue(e.description.contains("LAME")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("a.mp3").path))
    }

    func testFloatDetection() throws {
        let dir = try scratch()
        let f = dir.appendingPathComponent("f.wav"), i = dir.appendingPathComponent("i.wav")
        try tone(f, int24: false)
        try tone(i, int24: true)
        XCTAssertTrue(AudioExport.isFloatWAV(f))
        XCTAssertFalse(AudioExport.isFloatWAV(i))
    }

    func testMP3ExportWithInstalledEncoder() async throws {
        guard let encoder = AudioExport.findMP3Encoder() else { throw XCTSkip("neither lame nor ffmpeg is installed") }
        let dir = try scratch()
        for int24 in [false, true] {
            let src = dir.appendingPathComponent("score\(int24).wav")
            try tone(src, int24: int24)
            let dest = dir.appendingPathComponent("out\(int24).mp3")
            try await AudioExport.export(src, to: dest, format: .mp3, encoder: encoder)
            let b = [UInt8](try Data(contentsOf: dest))
            // An ID3 tag or an MPEG frame sync.
            XCTAssertTrue(b.starts(with: Array("ID3".utf8)) || (b.count > 1 && b[0] == 0xFF && b[1] & 0xE0 == 0xE0))
            XCTAssertGreaterThan(b.count, 4_000)
        }
    }
}

import Foundation

/// Copies a rendered WAV (the mockup or the mix) out of `renders/`, as WAV
/// or encoded to MP3 by LAME or ffmpeg, whichever is installed.
public enum AudioExport {
    public enum Format: String, Sendable, CaseIterable {
        case wav, mp3
        public var fileExtension: String { rawValue }
    }

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
    }

    /// What can encode MP3: LAME first (it encodes nothing else), then ffmpeg.
    public enum Encoder: Sendable, Equatable {
        case lame(String), ffmpeg(String)
    }

    static let searchPath = "/usr/bin:/usr/local/bin:/opt/homebrew/bin:/opt/local/bin"

    /// LAME or ffmpeg on PATH or in Homebrew's and MacPorts' folders.
    public static func findMP3Encoder(environment: [String: String] = ProcessInfo.processInfo.environment) -> Encoder? {
        let dirs = ((environment["PATH"] ?? "") + ":" + searchPath).split(separator: ":").map(String.init)
        func find(_ name: String) -> String? {
            dirs.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
        }
        if let lame = find("lame") { return .lame(lame) }
        if let ffmpeg = find("ffmpeg") { return .ffmpeg(ffmpeg) }
        return nil
    }

    /// The encoder's arguments for a high-quality VBR MP3 (about 190 kb/s).
    static func arguments(_ encoder: Encoder, source: URL, destination: URL) -> (String, [String]) {
        switch encoder {
        case .lame(let path):
            return (path, ["--quiet", "-V", "2", source.path, destination.path])
        case .ffmpeg(let path):
            return (path, ["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", source.path,
                           "-codec:a", "libmp3lame", "-q:a", "2", destination.path])
        }
    }

    /// Writes `source` (a WAV) to `destination` as `format`, replacing what
    /// is there only once the new file is complete.
    public static func export(_ source: URL, to destination: URL, format: Format,
                              encoder: Encoder? = findMP3Encoder()) async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else {
            throw Failure(description: "\(source.lastPathComponent) hasn't rendered yet")
        }
        let dir = destination.deletingLastPathComponent()
        let partial = dir.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial.\(format.fileExtension)")
        defer { try? fm.removeItem(at: partial) }
        switch format {
        case .wav:
            try fm.copyItem(at: source, to: partial)
        case .mp3:
            guard let encoder else {
                throw Failure(description: "MP3 export needs LAME or ffmpeg (brew install lame)")
            }
            // The encoders read a 32-bit float WAV unevenly: hand them
            // 24-bit PCM when the source is float.
            var input = source
            let pcm = dir.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).pcm.wav")
            defer { try? fm.removeItem(at: pcm) }
            if isFloatWAV(source) {
                let audio = try MixAudio.read(source)
                try MixAudio.write(pcm, channels: audio.channels, rate: audio.rate,
                                   samples: audio.samples.map { max(-1, min(1, $0)) }, int24: true)
                input = pcm
            }
            let (tool, args) = arguments(encoder, source: input, destination: partial)
            let result = try await ProcessRunner.run(tool, args)
            guard result.status == 0, let size = (try? fm.attributesOfItem(atPath: partial.path))?[.size] as? Int, size > 0 else {
                let name = URL(fileURLWithPath: tool).lastPathComponent
                throw Failure(description: "\(name) couldn't encode \(source.lastPathComponent) (exit \(result.status)): "
                    + String(result.stderrString.suffix(400)).trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: partial)
        } else {
            try fm.moveItem(at: partial, to: destination)
        }
    }

    /// Whether the WAV's samples are IEEE floats (format 3, or 3 inside
    /// WAVE_FORMAT_EXTENSIBLE).
    static func isFloatWAV(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4096) else { return false }
        let b = [UInt8](head)
        func u16(_ i: Int) -> Int { i + 1 < b.count ? Int(b[i]) | Int(b[i + 1]) << 8 : 0 }
        func u32(_ i: Int) -> Int { i + 3 < b.count ? u16(i) | u16(i + 2) << 16 : 0 }
        guard b.count >= 12, b[0..<4].elementsEqual("RIFF".utf8), b[8..<12].elementsEqual("WAVE".utf8) else { return false }
        var i = 12
        while i + 8 <= b.count {
            let size = u32(i + 4)
            if b[i..<i + 4].elementsEqual("fmt ".utf8) {
                let tag = u16(i + 8)
                if tag == 0xFFFE { return u16(i + 8 + 24) == 3 }
                return tag == 3
            }
            i += 8 + size + (size & 1)
        }
        return false
    }
}

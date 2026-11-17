import Foundation
import PondsideMixKernel

/// The incremental mix's audio: what a unit added to one bus channel, kept
/// sparse (silent stretches cost nothing), and the WAV files scsynth's
/// passes read and write.
public struct MixContribution: Sendable, Equatable {
    /// The frame (from the piece's start) of `segments`' offsets' origin.
    public var start: Int
    public var frames: Int
    public var segments: [Segment]

    public struct Segment: Sendable, Equatable {
        public var offset: Int
        public var samples: [Float]
    }

    public init(start: Int, frames: Int, segments: [Segment]) {
        self.start = start
        self.frames = frames
        self.segments = segments
    }

    /// Splits `samples` (mono) into its non-silent stretches, in chunks of
    /// `chunk` frames.
    public init(start: Int, samples: [Float], chunk: Int = 4096) {
        self.start = start
        frames = samples.count
        var segs: [Segment] = []
        samples.withUnsafeBufferPointer { p in
            guard let base = p.baseAddress, p.count > 0 else { return }
            let capacity = p.count / chunk + 2
            var pairs = [Int](repeating: 0, count: 2 * capacity)
            let n = pairs.withUnsafeMutableBufferPointer { pmk_segments(base, p.count, chunk, $0.baseAddress!, capacity) }
            for k in 0..<max(0, n) { segs.append(Segment(offset: pairs[2 * k], samples: Array(p[pairs[2 * k]..<pairs[2 * k + 1]]))) }
        }
        segments = segs
    }

    /// Adds this into `out`, whose first sample is frame `origin`.
    public func add(into out: inout [Float], origin: Int) {
        out.withUnsafeMutableBufferPointer { dst in
            for s in segments {
                let first = start + s.offset - origin
                s.samples.withUnsafeBufferPointer { src in
                    guard let d = dst.baseAddress, let p = src.baseAddress else { return }
                    pmk_add(d, dst.count, p, src.count, first)
                }
            }
        }
    }

    public var isSilent: Bool { segments.isEmpty }

    // MARK: File

    static let magic: UInt32 = 0x504D_4331   // "PMC1"

    public func encoded() -> Data {
        var d = Data()
        func put(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func put64(_ v: Int) { var x = UInt64(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        put(Self.magic); put64(start); put64(frames); put(UInt32(segments.count))
        for s in segments {
            put64(s.offset); put64(s.samples.count)
            s.samples.withUnsafeBufferPointer { d.append(UnsafeBufferPointer(start: UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: UInt8.self), count: $0.count * 4)) }
        }
        return d
    }

    public init?(data: Data) {
        let b = [UInt8](data)
        var i = 0
        func u32() -> UInt32? {
            guard i + 4 <= b.count else { return nil }
            defer { i += 4 }
            return UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
        }
        func i64() -> Int? {
            guard let lo = u32(), let hi = u32() else { return nil }
            return Int(UInt64(hi) << 32 | UInt64(lo))
        }
        guard u32() == Self.magic, let start = i64(), let frames = i64(), let n = u32() else { return nil }
        var segs: [Segment] = []
        for _ in 0..<n {
            guard let o = i64(), let c = i64(), i + c * 4 <= b.count else { return nil }
            var samples = [Float](repeating: 0, count: c)
            samples.withUnsafeMutableBytes { dst in b.withUnsafeBytes { src in dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: src[i..<(i + c * 4)])) } }
            i += c * 4
            segs.append(Segment(offset: o, samples: samples))
        }
        self.init(start: start, frames: frames, segments: segs)
    }
}

public enum MixAudio {
    public struct Failure: Error, CustomStringConvertible { public var description: String }

    /// A WAV file's samples, interleaved, as floats.
    public static func read(_ url: URL) throws -> (channels: Int, rate: Int, samples: [Float]) {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            func u16(_ i: Int) -> Int { Int(raw[i]) | Int(raw[i + 1]) << 8 }
            func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
            guard raw.count >= 12, raw[0] == 0x52, raw[8] == 0x57 else { throw Failure(description: "\(url.lastPathComponent) isn't a WAV file") }
            var i = 12, format = 0, channels = 0, rate = 0, bits = 0
            var body: Range<Int>?
            while i + 8 <= raw.count {
                let id = String(decoding: UnsafeRawBufferPointer(rebasing: raw[i..<(i + 4)]), as: UTF8.self)
                let size = u32(i + 4)
                if id == "fmt " {
                    format = u16(i + 8); channels = u16(i + 10); rate = u32(i + 12); bits = u16(i + 22)
                    if format == 0xFFFE, size >= 26 { format = u16(i + 32) }
                } else if id == "data" {
                    body = (i + 8)..<min(raw.count, i + 8 + size)
                }
                i += 8 + size + (size & 1)
            }
            guard let body, channels > 0 else { throw Failure(description: "\(url.lastPathComponent) has no audio") }
            var out: [Float]
            switch (format, bits) {
            case (3, 32):
                let n = body.count / 4
                out = [Float](repeating: 0, count: n)
                out.withUnsafeMutableBytes { $0.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[body.lowerBound..<(body.lowerBound + n * 4)])) }
            case (1, 16):
                let n = body.count / 2
                out = [Float](repeating: 0, count: n)
                for k in 0..<n { out[k] = Float(Int16(bitPattern: UInt16(u16(body.lowerBound + 2 * k)))) / 32768 }
            case (1, 24):
                let n = body.count / 3
                out = [Float](repeating: 0, count: n)
                for k in 0..<n {
                    let j = body.lowerBound + 3 * k
                    var x = Int(raw[j]) | Int(raw[j + 1]) << 8 | Int(raw[j + 2]) << 16
                    if x & 0x80_0000 != 0 { x -= 0x100_0000 }
                    out[k] = Float(x) / 8_388_608
                }
            default: throw Failure(description: "\(url.lastPathComponent): WAV format \(format)/\(bits) isn't read")
            }
            return (channels, rate, out)
        }
    }

    /// Writes interleaved samples as 32-bit float or 24-bit integer WAV.
    public static func write(_ url: URL, channels: Int, rate: Int, samples: [Float], int24: Bool = false) throws {
        let bytesPer = int24 ? 3 : 4
        let dataSize = samples.count * bytesPer
        var d = Data(capacity: 44 + dataSize)
        func put32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func put16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put32(36 + dataSize); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); put32(16); put16(int24 ? 1 : 3); put16(channels); put32(rate)
        put32(rate * channels * bytesPer); put16(channels * bytesPer); put16(bytesPer * 8)
        d.append(contentsOf: Array("data".utf8)); put32(dataSize)
        if int24 {
            var bytes = [UInt8](repeating: 0, count: dataSize)
            samples.withUnsafeBufferPointer { s in
                bytes.withUnsafeMutableBufferPointer { b in
                    if let sp = s.baseAddress, let bp = b.baseAddress { pmk_int24(sp, s.count, bp) }
                }
            }
            d.append(contentsOf: bytes)
        } else {
            samples.withUnsafeBytes { d.append(contentsOf: $0) }
        }
        try d.write(to: url, options: .atomic)
    }

    /// A 64-bit hash of samples (not cryptographic), fast enough for minutes of audio.
    public static func hash(_ samples: [Float], seed: UInt64 = 0x9E37_79B9_7F4A_7C15) -> UInt64 {
        samples.withUnsafeBufferPointer { p in
            guard let base = p.baseAddress else { return seed }
            return pmk_hash(base, p.count, seed)
        }
    }
}

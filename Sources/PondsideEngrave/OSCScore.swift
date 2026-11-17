import Foundation

/// An OSC score as scsynth reads it in non-real time (`scsynth -N`): a
/// sequence of bundles, each a 32-bit big-endian size and an OSC bundle
/// whose time tag is the score time in seconds as 32.32 fixed point.
///
/// The incremental mix (`IncrementalMix`) reads the score sclang's
/// recorder writes, keeps each message with its bundle's raw time tag, and
/// writes the reduced scores of its passes. Writing a message back gives
/// exactly the bytes it was read from, so a pass runs the patch's messages
/// at the same blocks as the whole score.
public struct OSCScore: Sendable, Equatable {
    public enum Value: Sendable, Hashable {
        case int(Int32)
        case float(Float)
        case double(Double)
        case int64(Int64)
        case string(String)
        case blob([UInt8])
        case symbol(String)
        /// A type tag without data: `T`, `F`, `N`, `I`, `[` and `]`.
        case tag(Character)

        public var number: Double? {
            switch self {
            case .int(let i): return Double(i)
            case .float(let f): return Double(f)
            case .double(let d): return d
            case .int64(let i): return Double(i)
            default: return nil
            }
        }

        public var text: String? {
            switch self {
            case .string(let s), .symbol(let s): return s
            default: return nil
            }
        }
    }

    public struct Message: Sendable, Hashable {
        /// The command, always with its slash (`/s_new`), whether the file
        /// named it or gave its number.
        public var command: String
        /// The number scsynth knows the command by, when the file used it.
        public var number: Int32?
        public var args: [Value]

        public init(command: String, number: Int32? = nil, args: [Value]) {
            self.command = command
            self.number = number
            self.args = args
        }
    }

    public struct Event: Sendable, Hashable {
        /// The bundle's time tag: seconds × 2³².
        public var tag: UInt64
        public var message: Message
        public var time: Double { Double(tag) / 4_294_967_296 }

        public init(tag: UInt64, message: Message) {
            self.tag = tag
            self.message = message
        }

        public init(time: Double, message: Message) {
            self.init(tag: OSCScore.tag(time), message: message)
        }
    }

    public var events: [Event]

    public init(events: [Event]) {
        self.events = events
    }

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
    }

    /// The time tag of `seconds`, rounded down.
    public static func tag(_ seconds: Double) -> UInt64 {
        UInt64(max(0, seconds) * 4_294_967_296)
    }

    // scsynth's command numbers (SC_Server's enumeration).
    static let commands: [Int32: String] = [
        0: "/none", 1: "/notify", 2: "/status", 3: "/quit", 4: "/cmd",
        5: "/d_recv", 6: "/d_load", 7: "/d_loadDir", 8: "/d_freeAll",
        9: "/s_new", 10: "/n_trace", 11: "/n_free", 12: "/n_run", 13: "/n_cmd",
        14: "/n_map", 15: "/n_set", 16: "/n_setn", 17: "/n_fill", 18: "/n_before", 19: "/n_after",
        20: "/u_cmd", 21: "/g_new", 22: "/g_head", 23: "/g_tail", 24: "/g_freeAll",
        25: "/c_set", 26: "/c_setn", 27: "/c_fill", 28: "/b_alloc", 29: "/b_allocRead",
        30: "/b_read", 31: "/b_write", 32: "/b_free", 33: "/b_close", 34: "/b_zero",
        35: "/b_set", 36: "/b_setn", 37: "/b_fill", 38: "/b_gen", 39: "/dumpOSC",
        40: "/c_get", 41: "/c_getn", 42: "/b_get", 43: "/b_getn", 44: "/s_get", 45: "/s_getn",
        46: "/n_query", 47: "/b_query", 48: "/n_mapn", 49: "/s_noid", 50: "/g_deepFree",
        51: "/clearSched", 52: "/sync", 53: "/d_free", 54: "/b_allocReadChannel",
        55: "/b_readChannel", 56: "/g_dumpTree", 57: "/g_queryTree", 58: "/error",
        59: "/s_newargs", 60: "/n_mapa", 61: "/n_mapan", 62: "/n_order", 63: "/p_new",
        64: "/version",
    ]

    // MARK: Reading

    public init(data: Data) throws {
        let b = [UInt8](data)
        var events: [Event] = []
        var i = 0
        while i + 4 <= b.count {
            let size = Int(Self.u32(b, i))
            let start = i + 4
            guard size > 0, start + size <= b.count else { throw Failure(description: "an OSC score bundle runs past the end of the file") }
            try Self.readBundle(b, start, start + size, into: &events)
            i = start + size
        }
        self.events = events
    }

    static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    static func u64(_ b: [UInt8], _ i: Int) -> UInt64 {
        UInt64(u32(b, i)) << 32 | UInt64(u32(b, i + 4))
    }

    static let bundleHeader = Array("#bundle".utf8) + [0]

    static func readBundle(_ b: [UInt8], _ start: Int, _ end: Int, into events: inout [Event]) throws {
        guard end - start >= 16, Array(b[start..<(start + 8)]) == bundleHeader else {
            throw Failure(description: "an OSC score element isn't a bundle")
        }
        let tag = u64(b, start + 8)
        var i = start + 16
        while i + 4 <= end {
            let size = Int(u32(b, i))
            let e = i + 4
            guard e + size <= end else { throw Failure(description: "an OSC element runs past its bundle") }
            if size >= 8, Array(b[e..<(e + 8)]) == bundleHeader {
                try readBundle(b, e, e + size, into: &events)
            } else {
                events.append(Event(tag: tag, message: try readMessage(b, e, e + size)))
            }
            i = e + size
        }
    }

    static func readString(_ b: [UInt8], _ i: inout Int, _ end: Int) throws -> String {
        var j = i
        while j < end, b[j] != 0 { j += 1 }
        guard j < end else { throw Failure(description: "an OSC string isn't terminated") }
        let s = String(decoding: b[i..<j], as: UTF8.self)
        i = (j + 4) & ~3
        return s
    }

    static func readMessage(_ b: [UInt8], _ start: Int, _ end: Int) throws -> Message {
        var i = start
        var command: String
        var number: Int32?
        if b[i] == 0 {
            // sclang writes a command given by number as a bare int32
            let n = Int32(bitPattern: u32(b, i))
            number = n
            command = commands[n] ?? "/#\(n)"
            i += 4
        } else {
            command = try readString(b, &i, end)
            if !command.hasPrefix("/") { command = "/" + command }
        }
        var args: [Value] = []
        guard i < end else { return Message(command: command, number: number, args: []) }
        let tags = try readString(b, &i, end)
        for t in tags.dropFirst() {
            switch t {
            case "i": args.append(.int(Int32(bitPattern: u32(b, i)))); i += 4
            case "f": args.append(.float(Float(bitPattern: u32(b, i)))); i += 4
            case "d": args.append(.double(Double(bitPattern: u64(b, i)))); i += 8
            case "h": args.append(.int64(Int64(bitPattern: u64(b, i)))); i += 8
            case "t": args.append(.int64(Int64(bitPattern: u64(b, i)))); i += 8
            case "s": args.append(.string(try readString(b, &i, end)))
            case "S": args.append(.symbol(try readString(b, &i, end)))
            case "b":
                let n = Int(u32(b, i))
                guard i + 4 + n <= end else { throw Failure(description: "an OSC blob runs past its message") }
                args.append(.blob(Array(b[(i + 4)..<(i + 4 + n)])))
                i += 4 + ((n + 3) & ~3)
            case "c", "r", "m": args.append(.int(Int32(bitPattern: u32(b, i)))); i += 4
            case "T", "F", "N", "I", "[", "]": args.append(.tag(t))
            default: throw Failure(description: "an OSC argument of type '\(t)' isn't supported")
            }
        }
        return Message(command: command, number: number, args: args)
    }

    // MARK: Writing

    static func pad(_ out: inout [UInt8]) {
        while out.count % 4 != 0 { out.append(0) }
    }

    static func put32(_ out: inout [UInt8], _ v: UInt32) {
        out += [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
    }

    static func put64(_ out: inout [UInt8], _ v: UInt64) {
        put32(&out, UInt32(v >> 32)); put32(&out, UInt32(v & 0xFFFF_FFFF))
    }

    static func putString(_ out: inout [UInt8], _ s: String) {
        out += Array(s.utf8); out.append(0); pad(&out)
    }

    public static func encode(_ m: Message) -> [UInt8] {
        var out: [UInt8] = []
        if let n = m.number { put32(&out, UInt32(bitPattern: n)) } else { putString(&out, m.command) }
        var tags = ","
        for a in m.args {
            switch a {
            case .int: tags += "i"
            case .float: tags += "f"
            case .double: tags += "d"
            case .int64: tags += "h"
            case .string: tags += "s"
            case .symbol: tags += "S"
            case .blob: tags += "b"
            case .tag(let c): tags.append(c)
            }
        }
        putString(&out, tags)
        for a in m.args {
            switch a {
            case .int(let i): put32(&out, UInt32(bitPattern: i))
            case .float(let f): put32(&out, f.bitPattern)
            case .double(let d): put64(&out, d.bitPattern)
            case .int64(let i): put64(&out, UInt64(bitPattern: i))
            case .string(let s), .symbol(let s): putString(&out, s)
            case .blob(let b): put32(&out, UInt32(b.count)); out += b; pad(&out)
            case .tag: break
            }
        }
        return out
    }

    /// The score as scsynth reads it: the events in order, those of one
    /// time tag in bundles of at most `limit` bytes (sclang's packet limit
    /// is 64 KB; scsynth reads up to 8 KB comfortably).
    public func encoded(limit: Int = 8000) -> Data {
        var out: [UInt8] = []
        var bundle: [UInt8] = []
        var bundleTag: UInt64?
        func flush() {
            guard let t = bundleTag else { return }
            var b: [UInt8] = Self.bundleHeader
            Self.put64(&b, t)
            b += bundle
            Self.put32(&out, UInt32(b.count))
            out += b
            bundle = []
            bundleTag = nil
        }
        for e in events {
            let m = Self.encode(e.message)
            if bundleTag != e.tag || bundle.count + m.count + 4 > limit { flush() }
            bundleTag = e.tag
            Self.put32(&bundle, UInt32(m.count))
            bundle += m
        }
        flush()
        return Data(out)
    }
}

extension OSCScore {
    /// The score with each command's completion message (an OSC message or
    /// bundle in a blob, as `Buffer.alloc(…, completionMessage:)` sends one)
    /// as an event of its own right after the command: in non-real time a
    /// command completes at once, so the message runs at the same moment.
    /// `tags` (one per event) are kept beside, the parent's for each lifted
    /// message.
    public func liftingCompletions(tags: [Character]) -> (OSCScore, [Character]) {
        var events: [Event] = [], outTags: [Character] = []
        for (i, e) in self.events.enumerated() {
            var m = e.message
            var lifted: [Message] = []
            // (not always the last argument: sclang's b_alloc puts a sample rate after it)
            if Self.completes.contains(m.command),
               let at = m.args.lastIndex(where: { if case .blob(let b) = $0 { return !b.isEmpty } else { return false } }),
               case .blob(let bytes) = m.args[at] {
                var inner: [Event] = []
                if bytes.count >= 8, Array(bytes[0..<8]) == Self.bundleHeader {
                    try? Self.readBundle(bytes, 0, bytes.count, into: &inner)
                } else if let one = try? Self.readMessage(bytes, 0, bytes.count) {
                    inner = [Event(tag: e.tag, message: one)]
                }
                if !inner.isEmpty {
                    lifted = inner.map(\.message)
                    m.args[at] = .int(0)   // no completion message (what sclang sends for none)
                }
            }
            let tag = i < tags.count ? tags[i] : "c"
            events.append(Event(tag: e.tag, message: m)); outTags.append(tag)
            for l in lifted { events.append(Event(tag: e.tag, message: l)); outTags.append(tag) }
        }
        return (OSCScore(events: events), outTags)
    }

    static let completes: Set<String> = ["/b_alloc", "/b_allocRead", "/b_allocReadChannel", "/b_read", "/b_readChannel",
                                         "/b_write", "/b_free", "/b_zero", "/b_close", "/d_recv", "/d_load", "/d_loadDir"]
}

extension OSCScore.Message {
    /// `s_new` and friends: a number argument, whatever its OSC type.
    public func number(at i: Int) -> Double? { i < args.count ? args[i].number : nil }
    public func int(at i: Int) -> Int? { number(at: i).map { Int($0) } }
    public func text(at i: Int) -> String? { i < args.count ? args[i].text : nil }
}

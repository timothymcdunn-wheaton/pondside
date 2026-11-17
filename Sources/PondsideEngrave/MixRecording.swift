import Foundation

/// What sclang's recorder tells the incremental mix besides the OSC score
/// (docs/INCREMENTAL_MIX_PLAN.md): how to run scsynth, the cue times, when
/// each bus was allocated and freed, which messages setup sent, and for
/// every SynthDef the buses, buffers and nodes its UGens reach.
///
/// The render script writes it with `PondsideMix.writeMeta` (the class in
/// `classSource`, compiled with the render's own clock class).
public struct MixMeta: Sendable, Equatable {
    /// How a SynthDef input names a bus, buffer or node.
    public enum Spec: Sendable, Hashable {
        /// The node's control at this index, plus an offset.
        case control(Int, Double)
        /// The control at this index plus something computed: one of the
        /// channels of the bus allocated there.
        case controlBlock(Int)
        case constant(Double)
        /// A LocalBuf or an FFT chain: not a buffer the patch allocated.
        case derived
        case unknown

        init(_ text: String) {
            switch text.first {
            case "k": self = Double(text.dropFirst()).map { .constant($0) } ?? .unknown
            case "c":
                let parts = text.dropFirst().split(separator: "+", maxSplits: 1)
                if parts.count == 2, let i = Int(parts[0]), let o = Double(parts[1]) { self = .control(i, o) } else { self = .unknown }
            case "C": self = Int(text.dropFirst()).map { .controlBlock($0) } ?? .unknown
            case "l": self = .derived
            default: self = .unknown
            }
        }
    }

    public struct IO: Sendable, Equatable {
        public enum Kind: String, Sendable {
            case read = "In", feedback = "InFeedback", out = "Out", replace = "ReplaceOut", xout = "XOut", offset = "OffsetOut"
        }
        public var kind: Kind
        public var audio: Bool
        public var bus: Spec
        public var channels: Int
        public init(kind: Kind, audio: Bool, bus: Spec, channels: Int) {
            self.kind = kind; self.audio = audio; self.bus = bus; self.channels = channels
        }
        public var writes: Bool { kind == .out || kind == .replace || kind == .xout || kind == .offset }
        /// ReplaceOut and XOut read what is on the bus before replacing it.
        public var replaces: Bool { kind == .replace || kind == .xout }
    }

    public struct Control: Sendable, Equatable {
        public var name: String
        public var index: Int
        public var defaults: [Double]
        public init(name: String, index: Int, defaults: [Double]) { self.name = name; self.index = index; self.defaults = defaults }
    }

    public struct Def: Sendable, Equatable {
        public var name: String
        /// nil: sclang has no UGen graph for it (a def read from a file or
        /// sent as bytes), so nothing is known about what it touches.
        public var analysed: Bool
        public var controls: [Control] = []
        public var io: [IO] = []
        public var bufferReads: [Spec] = []
        public var bufferWrites: [Spec] = []
        /// Inputs naming a node (`Pause`, `Free`).
        public var nodeTargets: [Spec] = []
        /// doneAction inputs (EnvGen, Line, PlayBuf…).
        public var doneActions: [Spec] = []
        public var randIDs: [Spec] = []
        /// UGen classes from outside the core class library.
        public var extensions: [String] = []

        public init(name: String, analysed: Bool) { self.name = name; self.analysed = analysed }

        public func control(named name: String) -> Control? { controls.first { $0.name == name } }

        /// The control holding parameter `index` (array controls span several).
        public func control(at index: Int) -> (Control, Int)? {
            for c in controls where index >= c.index && index < c.index + max(1, c.defaults.count) { return (c, index - c.index) }
            return nil
        }
    }

    public struct Era: Sendable, Equatable {
        public var time: Double
        public var audio: Bool
        public var allocated: Bool
        public var index: Int
        public var channels: Int
    }

    public var program = ""
    /// The core UGen plugins' folder (a pass whose defs use no others loads only these).
    public var plugins = ""
    public var options = ""
    public var sampleRate = 48000.0
    public var end = 0.0
    public var outputs = 2
    public var inputs = 2
    public var audioBuses = 1024
    public var controlBuses = 16384
    public var blockSize = 64
    public var cues: [(time: Double, name: String)] = []
    public var eras: [Era] = []
    /// One character per OSC score message: `p` Pondside's own, `s` setup, `c` the piece.
    public var tags: [Character] = []
    public var defs: [String: Def] = [:]

    public init() {}

    public static func == (a: MixMeta, b: MixMeta) -> Bool {
        a.program == b.program && a.options == b.options && a.sampleRate == b.sampleRate && a.end == b.end
            && a.cues.map(\.time) == b.cues.map(\.time) && a.cues.map(\.name) == b.cues.map(\.name)
            && a.eras == b.eras && a.tags == b.tags && a.defs == b.defs
    }

    /// The tab-separated lines `PondsideMix.writeMeta` writes.
    public init(text: String) {
        var current: Def?
        func close() { if let d = current { defs[d.name] = d }; current = nil }
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard let key = f.first else { continue }
            func num(_ i: Int) -> Double? { i < f.count ? Double(f[i]) : nil }
            switch key {
            case "program": program = f.count > 1 ? f[1] : ""
            case "plugins": plugins = f.count > 1 ? f[1] : ""
            case "options": options = f.count > 1 ? f[1] : ""
            case "sr": sampleRate = num(1) ?? sampleRate
            case "end": end = num(1) ?? end
            case "outs": outputs = num(1).map { Int($0) } ?? outputs
            case "ins": inputs = num(1).map { Int($0) } ?? inputs
            case "audioBuses": audioBuses = num(1).map { Int($0) } ?? audioBuses
            case "controlBuses": controlBuses = num(1).map { Int($0) } ?? controlBuses
            case "block": blockSize = num(1).map { Int($0) } ?? blockSize
            case "cue": if let t = num(1), f.count > 2 { cues.append((t, f[2])) }
            case "era":
                if let t = num(1), f.count > 5, let i = Int(f[4]), let n = Int(f[5]) {
                    eras.append(Era(time: t, audio: f[2] == "audio", allocated: f[3] == "alloc", index: i, channels: n))
                }
            case "tags": tags = f.count > 1 ? Array(f[1]) : []
            case "def":
                close()
                if f.count > 1 { current = Def(name: f[1], analysed: !(f.count > 2 && f[2] == "opaque")) }
            case "ctl":
                if f.count > 4, let i = Int(f[2]) {
                    current?.controls.append(Control(name: f[1], index: i,
                                                     defaults: f[4].split(separator: ",").compactMap { Double($0) }))
                }
            case "io":
                if f.count > 4, let kind = IO.Kind(rawValue: f[1]), let n = Int(f[4]) {
                    current?.io.append(IO(kind: kind, audio: f[2] == "audio", bus: Spec(f[3]), channels: n))
                }
            case "buf":
                if f.count > 2 { if f[1] == "w" { current?.bufferWrites.append(Spec(f[2])) } else { current?.bufferReads.append(Spec(f[2])) } }
            case "node": if f.count > 1 { current?.nodeTargets.append(Spec(f[1])) }
            case "done": if f.count > 1 { current?.doneActions.append(Spec(f[1])) }
            case "rand": if f.count > 1 { current?.randIDs.append(Spec(f[1])) }
            case "ext": if f.count > 1 { current?.extensions.append(f[1]) }
            default: break
            }
        }
        close()
    }

    /// The sclang classes the render compiles beside its clock: a bus
    /// allocator that logs allocations, and the metadata writer.
    public static let classSource = #"""
    // Pondside's incremental mix (generated for one render, never saved).
    PondsideBusRecorder {
    	var <>real, <>rate, <>log, <>now;
    	*new { |real, rate, log, now| ^super.newCopyArgs(real, rate, log, now) }
    	alloc { |n ... rest| var i = real.alloc(n, *rest); if(i.notNil) { log.add([now.value, rate, \alloc, i, n]) }; ^i }
    	free { |address| log.add([now.value, rate, \free, address, 0]); ^real.free(address) }
    	doesNotUnderstand { |selector ... args| ^real.performList(selector, args) }
    }

    PondsideMix {
    	classvar <bufferInputs, <doneInputs;
    	*initClass {
    		bufferInputs = IdentityDictionary[
    			\PlayBuf -> [[0, \r]], \BufRd -> [[0, \r]], \BufWr -> [[0, \w]], \RecordBuf -> [[0, \w]],
    			\GrainBuf -> [[2, \r], [7, \r]], \TGrains -> [[1, \r]], \Warp1 -> [[0, \r], [4, \r]],
    			\DiskIn -> [[0, \r]], \VDiskIn -> [[0, \r]], \DiskOut -> [[0, \w]],
    			\Osc -> [[0, \r]], \OscN -> [[0, \r]], \COsc -> [[0, \r]], \VOsc -> [[0, \r]], \VOsc3 -> [[0, \r]],
    			\Shaper -> [[0, \r]], \Index -> [[0, \r]], \IndexL -> [[0, \r]], \WrapIndex -> [[0, \r]],
    			\FoldIndex -> [[0, \r]], \DetectIndex -> [[0, \r]], \IndexInBetween -> [[0, \r]],
    			\BufDelayN -> [[0, \w]], \BufDelayL -> [[0, \w]], \BufDelayC -> [[0, \w]],
    			\BufCombN -> [[0, \w]], \BufCombL -> [[0, \w]], \BufCombC -> [[0, \w]],
    			\BufAllpassN -> [[0, \w]], \BufAllpassL -> [[0, \w]], \BufAllpassC -> [[0, \w]],
    			\FFT -> [[0, \w]], \IFFT -> [[0, \r]], \PartConv -> [[2, \r]], \Convolution2 -> [[1, \r]],
    			\Convolution2L -> [[1, \r]], \StereoConvolution2L -> [[1, \r], [2, \r]],
    			\ScopeOut -> [[0, \w]], \ScopeOut2 -> [[0, \w]],
    			\BufFrames -> [[0, \r]], \BufDur -> [[0, \r]], \BufSampleRate -> [[0, \r]], \BufRateScale -> [[0, \r]],
    			\BufChannels -> [[0, \r]], \BufSamples -> [[0, \r]], \SetBuf -> [[0, \w]], \ClearBuf -> [[0, \w]],
    			\Dbufrd -> [[0, \r]], \Dbufwr -> [[0, \w]], \GrainSin -> [[4, \r]], \GrainFM -> [[6, \r]], \GrainIn -> [[4, \r]]
    		];
    		doneInputs = IdentityDictionary[\EnvGen -> 4, \Line -> 3, \XLine -> 3, \Linen -> 4, \PlayBuf -> 5,
    			\DetectSilence -> 3, \DemandEnvGen -> 9, \Duty -> 2];
    	}

    	// how an input names a bus, buffer or node: c<index>+<offset> (a control), k<value>,
    	// C<index> (a control plus something computed), l (a LocalBuf or FFT chain), ? (computed)
    	*trace { |x|
    		var a, b;
    		^case
    		{ x.isNumber } { "k" ++ x.asFloat }
    		{ x.isKindOf(OutputProxy) and: { x.source.isKindOf(Control) or: { x.source.isKindOf(AudioControl) } } } {
    			"c" ++ (x.source.specialIndex + x.outputIndex) ++ "+0"
    		}
    		{ x.isKindOf(BinaryOpUGen) and: { x.operator == '+' or: { x.operator == '-' } } } {
    			a = this.trace(x.inputs[0]); b = this.trace(x.inputs[1]);
    			if(x.operator == '-' and: { b[0] == $k }) { b = "k" ++ b.drop(1).asFloat.neg };
    			case
    			{ a[0] == $c and: { b[0] == $k } } { this.offset(a, b.drop(1).asFloat) }
    			{ b[0] == $c and: { a[0] == $k } and: { x.operator == '+' } } { this.offset(b, a.drop(1).asFloat) }
    			{ a[0] == $k and: { b[0] == $k } } { "k" ++ (a.drop(1).asFloat + b.drop(1).asFloat) }
    			// a control plus something computed (In.kr(bands + i)): somewhere in the bus allocated there
    			{ a[0] == $c or: { a[0] == $C } } { "C" ++ a.drop(1).split($+)[0] }
    			{ (b[0] == $c or: { b[0] == $C }) and: { x.operator == '+' } } { "C" ++ b.drop(1).split($+)[0] }
    			{ "?" }
    		}
    		// a LocalBuf or an FFT chain (its buffer is the FFT's own input): the synth's own
    		{ x.isKindOf(LocalBuf) or: { x.isKindOf(PV_ChainUGen) } or: {
    			x.isKindOf(OutputProxy) and: { x.source.isKindOf(LocalBuf) or: { x.source.isKindOf(PV_ChainUGen) } } } } { "l" }
    		{ "?" }
    	}
    	*offset { |c, n| var parts = c.drop(1).split($+); ^"c" ++ parts[0] ++ "+" ++ (parts[1].asFloat + n) }

    	*core { |ugen| ^ugen.class.filenameSymbol.asString.contains("SCClassLibrary") }

    	*describe { |desc, f|
    		var def = desc.def, children = def !? { def.children };
    		if(children.isNil) { f.write("def\t" ++ desc.name ++ "\topaque\n"); ^this };
    		f.write("def\t" ++ desc.name ++ "\n");
    		desc.controls.do { |c|
    			var d = c.defaultValue.asArray.collect { |v| if(v.isNumber) { v.asFloat } { 0.0 } };
    			f.write("ctl\t" ++ c.name ++ "\t" ++ c.index ++ "\t" ++ d.size ++ "\t" ++ d.join(",") ++ "\n");
    		};
    		children.do { |u|
    			var name = u.class.name, io, n;
    			case
    			{ u.isKindOf(XOut) } { io = [\XOut, u.inputs[0], u.inputs.size - 2] }
    			{ u.isKindOf(ReplaceOut) } { io = [\ReplaceOut, u.inputs[0], u.inputs.size - 1] }
    			{ u.isKindOf(OffsetOut) } { io = [\OffsetOut, u.inputs[0], u.inputs.size - 1] }
    			{ u.isKindOf(LocalOut) } { }
    			{ u.isKindOf(Out) } { io = [\Out, u.inputs[0], u.inputs.size - 1] }
    			{ u.isKindOf(InFeedback) } { io = [\InFeedback, u.inputs[0], u.channels.size] }
    			{ u.isKindOf(LocalIn) } { }
    			{ u.isKindOf(In) or: { u.isKindOf(InTrig) } or: { u.isKindOf(LagIn) } } { io = [\In, u.inputs[0], u.channels.size] };
    			io !? { f.write("io\t" ++ io[0] ++ "\t" ++ u.rate ++ "\t" ++ this.trace(io[1]) ++ "\t" ++ io[2] ++ "\n") };
    			(bufferInputs[name] ?? { if(name.asString.beginsWith("PV_")) { [[0, \w]] } }).do { |p|
    				if(p[0] < u.inputs.size) { f.write("buf\t" ++ p[1] ++ "\t" ++ this.trace(u.inputs[p[0]]) ++ "\n") }
    			};
    			doneInputs[name] !? { |i| if(i < u.inputs.size) { f.write("done\t" ++ this.trace(u.inputs[i]) ++ "\n") } };
    			if(u.isKindOf(Pause) or: { u.isKindOf(Free) }) { f.write("node\t" ++ this.trace(u.inputs[1]) ++ "\n") };
    			if(u.isKindOf(RandID)) { f.write("rand\t" ++ this.trace(u.inputs[0]) ++ "\n") };
    			if(this.core(u).not) {
    				f.write("ext\t" ++ name ++ "\n");
    				// a plugin's buffer inputs aren't known: any control or constant input of one
    				// that looks like it plays or records may name a buffer it reads
    				if("buf|Buf|Grain|Disk|Rec|Play|Sampl|Loop".matchRegexp(name.asString)) {
    					u.inputs.do { |x| var t = this.trace(x); if(t[0] == $c or: { t[0] == $k }) { f.write("buf\tr\t" ++ t ++ "\n") } }
    				}
    			};
    		};
    	}

    	*writeMeta { |path, program, options, sampleRate, end, cues, eras, tags|
    		File.use(path, "w", { |f|
    			f.write("program\t" ++ program ++ "\n");
    			f.write("plugins\t" ++ ([Platform.resourceDir +/+ "plugins", Platform.resourceDir.dirname +/+ "plugins",
    				Platform.resourceDir +/+ "../lib/SuperCollider/plugins"].detect { |p| File.exists(p) } ? "") ++ "\n");
    			f.write("options\t" ++ options.asOptionsString ++ "\n");
    			f.write("sr\t" ++ sampleRate ++ "\n");
    			f.write("end\t" ++ end ++ "\n");
    			f.write("outs\t" ++ options.numOutputBusChannels ++ "\n");
    			f.write("ins\t" ++ options.numInputBusChannels ++ "\n");
    			f.write("audioBuses\t" ++ options.numAudioBusChannels ++ "\n");
    			f.write("controlBuses\t" ++ options.numControlBusChannels ++ "\n");
    			f.write("block\t" ++ options.blockSize ++ "\n");
    			cues.do { |c| f.write("cue\t" ++ c.time ++ "\t" ++ c.name ++ "\n") };
    			eras.do { |e| f.write("era\t" ++ e[0] ++ "\t" ++ e[1] ++ "\t" ++ e[2] ++ "\t" ++ e[3] ++ "\t" ++ e[4] ++ "\n") };
    			f.write("tags\t" ++ tags ++ "\n");
    			SynthDescLib.global.synthDescs.values.do { |d| this.describe(d, f) };
    		});
    	}

    	// the passes' own defs: feeders (a cached sum onto a bus), taps (what a unit adds to a bus) and the seeder
    	*writeHelpers { |dir, maxChannels = 16|
    		(1..maxChannels).do { |n|
    			SynthDef(("pondsideFeed" ++ n).asSymbol, { |buf, bus, shadow|
    				var s = PlayBuf.ar(n, buf, 1, 1, 0, 0);
    				Out.ar(bus, s); Out.ar(shadow, s)
    			}).writeDefFile(dir);
    			SynthDef(("pondsideTap" ++ n).asSymbol, { |buf, bus, shadow|
    				RecordBuf.ar(In.ar(bus, n) - In.ar(shadow, n), buf, loop: 0)
    			}).writeDefFile(dir);
    		};
    		// a control bus: its whole value, once per block
    		SynthDef(\pondsideFeedK, { |buf, bus|
    			ReplaceOut.kr(bus, BufRd.kr(1, buf, Phasor.kr(0, 1, 0, 2 ** 24), 0, 1))
    		}).writeDefFile(dir);
    		SynthDef(\pondsideTapK, { |buf, bus|
    			BufWr.kr(In.kr(bus), buf, Phasor.kr(0, 1, 0, 2 ** 24), 0)
    		}).writeDefFile(dir);
    		SynthDef(\pondsideSeed, { |id = 0, seed = 1| RandID.ir(id); RandSeed.ir(1, seed) }).writeDefFile(dir);
    	}
    }
    """#
}

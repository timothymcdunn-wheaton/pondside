# Incremental Mix Plan

**Status (2026-11-17):** Phases 0–5 built and checked on the test score;
Phase 6 (playing before the mix finishes) not started. The XCTest suite
hasn't run (no Xcode where this was built): run it before relying on it.
See "Progress and handoff" at the end before continuing. This plan makes
`pondside mix` render only what an edit changed, and run the rest in
parallel. The render as built is described in docs/SUPERCOLLIDER.md, "The
offline render".

## Why

A mix is one scsynth NRT render of the whole OSC score on one core. For a
five-minute score with a dozen effect chains it takes about 45 s of the
52 s total; the other ~6.5 s are sclang (setup and the patch's patterns).
Most edits change a small part of the piece, yet every mix pays the full
45 s.

## Decisions

- **Every effect is treated as nonlinear.** Nothing is inferred about
  linearity, and nothing is subtracted from a cached signal. An effect
  whose input changed renders again from its own start, fed from the cache.
- **The unit of caching is a slice of the OSC score**, not a recording of
  each node. A unit is the set of nodes sharing a time group and a depth
  (below). A recording of a unit is its *contribution*: what it added to
  each bus it writes.
- **The cache is disposable and keyed by content** (like
  `PondsideEngrave/RenderCache`). It lives in
  `~/Library/Caches/Pondside/Mix/<score hash>/`. The `.ly` and the patch
  stay the only sources of truth.
- **A full single-pass render remains the fallback** for anything the
  planner can't analyse. The fallback is never wrong, only slow.
- **The OSC score is still produced exactly as today**, by sclang's
  recorder (`PatchRender.script`). Only what happens after the recorder
  changes. sclang is skipped altogether when its inputs didn't change
  (Phase 4).

## How it works

### 1. Recording (unchanged, plus metadata)

The recorder already keeps every message with its score time. The render
script additionally dumps:
- for each SynthDef: the buses it reads and writes, and which of those
  are written with `ReplaceOut`/`XOut`. These come from
  `SynthDesc.inputs`/`outputs` (`IODesc.startingChannel`: a control name,
  a constant, or untraceable). The dump also lists the buffer UGens
  (`BufWr`, `RecordBuf`, `PlayBuf`, `BufRd`, `GrainBuf`, …) and their
  `bufnum` input, traced the same way through `SynthDef.children`;
- a content hash of each def's bytes;
- the cue times (already in `renders/<name>.cues`).

The planner (Swift, in `PondsideEngrave`, so it stays portable) builds on
`PatchActivity`, which already parses the dump and replays the node tree.

### 2. Units

- **Time group.** A node belongs to the cue whose window
  `[t_k, t_{k+1})` contains its `s_new`. Nodes created during setup (before
  the piece starts) form the group `setup`. Grouping by time, not by the
  thread that sent the message, is robust to patterns, which run as their
  own routines.
- **Depth.** A node that reads no bus written by another node has depth
  0. A node that reads a bus written at depth *d* has depth *d*+1.
- **Version on `ReplaceOut`.** A node that reads and replaces a bus (the
  test score's `master_vol`: `In.ar(0)` → `ReplaceOut.ar(0)`) starts a new
  version of that bus. It is the reader of the old version and the only
  writer of the new one. Nodes that write the bus after it add to the new
  version.
- **Messages to a node join the node's unit.** These are `n_set`,
  `n_map`, `n_run` and `n_free`, even when another cue sends them, as when
  cue 6 sets a setup reverb's mix.
- **Split by connection.** Within one (time group, depth), nodes that share
  no bus (audio or control) and no buffer are separate units. Without this
  split, the test score's six pattern chains (`~withFx`, one nested `Pfxb`
  chain per pattern, all started in cue 1) would be one unit at each
  depth, and an edit to `\pb1` would re-render every chain.
- **Merges.** Units are merged when they form a cycle (`InFeedback`
  across units) or when two of them write the same buffer. A node with a
  UGen that acts on another node (`Pause`, `Free`, whose target is often
  read from a control bus) is merged with every node whose bus it reads.
  An example is the test score's `\fx_pause` watcher, which pauses a chain's
  effect while its mix is 0.
- **Tiny units are merged** into a neighbour of the same depth, so a pass
  is worth its startup.

### 3. A pass per unit

Each dirty unit renders in its own scsynth NRT process. The pass contains:
- the group tree (every `g_new`, which is cheap);
- the unit's nodes and messages, at their original times. A placement
  relative to a node outside the unit (`addAfter` it) becomes the same
  position in that node's group;
- a **seeder** at time 0 that seeds every random generator the unit's
  defs use (`RandSeed` on generator 0, and on any `RandID` the defs name),
  from the unit's key;
- **feeders:** one synth per bus the unit reads, placed at the head of the
  root group. Each plays the cached sum of all lower-depth contributions
  to that bus (`PlayBuf` from a float32 file) with `Out`. For `~live` the
  source is the mockup itself (mono sum ×0.5, as `\pondsideMockup` makes it);
- **taps:** one `DiskOut` synth per bus the unit writes, placed at the tail
  of the root group. Each records `In.ar(bus)` minus that bus's feeder
  signal. Files are float32 WAV;
- **buffers:** each buffer the unit reads is set up as the original
  messages set it up. A buffer written by another unit is loaded from the
  file that unit wrote with `b_write` at its end. A unit whose buffer
  another unit reads writes it with `b_write` at its end.
- only the defs the unit uses (`d_load` each), not the whole `defs`
  folder.

No node in a pass reads another node of the same pass across a bus,
because depths differ. So the only ordering that matters inside a pass is
the original's.

### 4. Keys and the cache

A unit's key is a `ContentHash` of:
- its normalized spec. This is each node's def hash, its `s_new` time and
  args, and the messages sent to it. Node IDs are replaced by ordinals
  within the unit, and buffer numbers by the buffer's content key (file
  path, size, mtime and range, or its `b_alloc`/`b_gen` messages, or the
  writing unit's key);
- for each bus it reads, the hash of the summed input **over the unit's
  lifetime window only**. A note edit late in the piece therefore leaves
  every earlier unit's key alone, even though those units read `~live`;
- the scsynth version and the render's sample rate.

The cache holds `contrib/<key>/<bus>.wav`, the buffers written with
`b_write`, and a manifest per mix listing the units and their keys.
Old keys stay until an LRU cap is reached (default 2 GB), so undo and
redo re-mix without rendering.

**Lifetime windows.** NRT reports no `/n_end`. A unit's window runs from
its first `s_new` to whichever comes first:
- the point after its last `gate 0`/`n_free` where its taps have gone
  silent (−120 dBFS for 0.5 s);
- the end of the piece, for a node with no gate and no `n_free`.

This errs toward rendering more, never less.

### 5. Scheduling and mixing

1. The planner sorts units by depth, then computes keys in depth order.
   An input sum can't be hashed until the contributions under it exist.
2. Units with a cached key are skipped. Dirty units at one depth run in
   parallel: one scsynth per core, at most `ProcessInfo.activeProcessorCount − 1`.
3. When a depth is done, Swift sums the contributions to each bus that a
   higher depth reads (float32, streamed). This is the feeder file for the
   next depth.
4. The mix is the sum of the contributions to the final version of the
   output buses, written as int24 to `renders/<name>.mix.wav`, replacing the
   old mix only when complete (as today).

`pondside mix` prints how many units rendered, which ones dominated the
time, and why each was dirty (spec changed, or which input changed and
when). An edit that unexpectedly re-renders everything is then visible.

### 6. Fallback

The planner falls back to today's single render when:
- a def's bus or buffer index can't be traced;
- a reader of a bus sits before one of that bus's writers in execution
  order. `In.ar` sees only earlier writers, and the feeder gives the full
  sum. Detected from the replayed tree;
- raw-address or bundle forms the planner doesn't model (`n_order`,
  `g_freeAll` racing a pass boundary, `/b_setn` with computed ranges);
- the unit graph is empty or has a single unit.

The fallback seeds its single pass the same way, so fallback mixes are
reproducible too.

## Phases

### Phase 0 — Determinism
- Engine (`HandlerSync.swift`'s `pondside.scd`): run setup with
  `thisThread.randSeed = <fixed>`, and each cue handler's routine with a
  seed derived from the cue's name. Routines and patterns a cue starts
  inherit from it.
- The render: a seeder synth in the existing single pass.
- Test: two renders of a patch that uses `rrand`, `TRand` and `Pwhite` are
  bit-identical. Note in docs/SUPERCOLLIDER.md that mixes are now
  reproducible.

### Phase 1 — Planner
- The SynthDef IO/buffer dump in the render script.
- `MixPlan` (PondsideEngrave): units, depths, `ReplaceOut` versions,
  merges, the fallback reasons, and lifetime-window bounds from messages.
- Unit tests on dumps from fixture patches, which need no scsynth:
  sources → shared reverb → master; a cue-scoped effect; a feedback pair
  across cues; record-then-play buffers; an untraceable bus index.

### Phase 2 — Passes and the mix
- Pass generation: the reduced OSC score with feeders, taps, the seeder and
  `b_write`/`b_allocRead`.
- An NRT runner for one pass, float32 WAV reading and summing, and the
  final int24 write.
- Equivalence test: a randomness-free fixture patch rendered by units equals
  the single render within −120 dB. With randomness the two differ by
  design, because the random stream is per unit, not shared.

### Phase 3 — Cache
- Keys, windowed input hashes, the manifest, the LRU cap, and taps
  trimmed to the lifetime window.
- Tests: a no-op re-mix renders nothing. An edit to one cue renders only
  that cue's units and those downstream. Undo re-mixes from the cache.

### Phase 4 — Skipping sclang
- When the patch, the files it loads and the cue times match the last
  recording, reuse its OSC score and metadata. Only `~live`'s content
  changed, so only the windowed hashes are recomputed. The last run's cue
  errors are reported again.

### Phase 5 — Parallel passes
- A concurrency-limited scheduler over depths, with cancellation when a
  newer mix starts. The app already restarts a stale mix.

### Phase 6 (optional) — Playing before it finishes
- Render dirty units nearest the playhead first. ⌘⌥P plays the sum of
  cached contributions, with the stale contribution standing in for a unit
  still rendering, and swaps each in when its pass ends.

## Expected savings (test score)

The test score's cost is mostly its pattern chains: each `~withFx` pattern
has its own six-effect chain (tail, fbDelay, ripples, reverb, granulator,
decimate), started in cue 1 and running to the end. Later cues control the
chains through their control buses (`~fx.(…)`, `~glide`). Because effects
are treated as nonlinear, a change to a chain's input or controls anywhere
re-renders that whole chain from cue 1. The chains are independent of each
other, so the other chains stay cached, and dirty chains run in parallel.

Mix time ≈ sclang (≈ 6.5 s, paid by every patch edit) + the longest dirty
chain + planning and mixing (< 1 s).

| Edit | Re-renders | Rough mix time (today 52 s) |
|---|---|---|
| none (re-mix, undo) | nothing | < 1 s |
| a cue's code for one pattern (`~fx.(\pb3, …)`, a `~pb3.set`) | that pattern's chain + the master | 10–16 s |
| shared code (`fx-chain.scd`, `~fxDefaults`, a loop over all patterns) | most chains, in parallel | 12–18 s |
| a live effect on the flute (`lfx_*`, cue-scoped) | that effect's units + the master | 8–10 s |
| a note late in the piece (no patch edit) | units on `~live` overlapping the change; sclang skipped | 2–6 s |
| setup changed (a bus or def added) | everything, in parallel | 12–18 s |

These figures are estimates, assuming the chains cost about the same. The
spike below measures them.

## Spike before Phase 1 (≈ 1 day)

Measure, before building anything:
1. Keep the OSC score of one test-score mix (`PONDSIDE_MIX_KEEP=<dir>`).
2. With a throwaway script, split it by pattern chain (by the `Pbus`
   groups) and time scsynth on each part, and on the master with silence.
3. The result is each chain's share of the 45 s, and whether one chain or
   a setup unit dominates. If one does, the savings are capped by it, and
   pipelining depths in time chunks (rendering depth *d*+1 as depth *d*
   streams) becomes worth adding.

## Progress and handoff (2026-11-17)

### Where the code is

All of it is in the worktree `/Users/maestro/Documents/Coding/pondside2`,
branch `agent/incremental-mix`, based on `11b8081` (the commit that added
this plan) of `claude/gifted-franklin-xv9ztm`. The work in progress is
committed there ("WIP: incremental mix"). The original checkout
(`../pondside`) is untouched. The worktree-task flow still has to merge it
back once validation passes (below).

| File | What |
|---|---|
| `Sources/PondsideEngrave/OSCScore.swift` | binary OSC score: read (raw time tags kept, numbered commands named), write (bundles ≤ 8 KB), `liftingCompletions` (a command's completion message becomes its own event) |
| `Sources/PondsideEngrave/MixRecording.swift` | `MixMeta` (parses `meta.txt`) and `MixMeta.classSource`: the sclang classes `PondsideBusRecorder` (logs bus allocations) and `PondsideMix` (`writeMeta`: per-SynthDef bus/buffer/node/doneAction/RandID inputs traced to controls; `writeHelpers`: the passes' feeder, tap and seeder defs) |
| `Sources/PondsideEngrave/MixPlan.swift` | the planner: replays the node tree (positions for execution order), resolves each node's buses with eras (allocations) and versions (`ReplaceOut`/`XOut`), unions nodes into units (rules a–g in the code comments), checks order, computes each unit's inputs/outputs and events, topological order, `fallback` reasons |
| `Sources/PondsideEngrave/IncrementalMix.swift` | keeps the recording in the cache, keys (`specKey` + input hashes), pass scores (feeders/taps/seeders, add-action rewrites, per-def `d_load`), the scheduler (`jobs` at once), scsynth runs, contribution files, the final sum, the whole-score fallback, cache trimming |
| `Sources/PondsideEngrave/MixAudio.swift` | `MixContribution` (sparse per-channel audio, `.pmc` files), WAV float/int24 read and write, sample hash |
| `Sources/PondsideMixKernel/` | C target (`-O2` even in debug): sum, hash, silence segments, int24, interleave |
| `Sources/PondsideEngrave/PatchRender.swift` | the render script: seeds setup, logs bus allocations, tags setup vs piece messages, writes `score.osc` + `meta.txt` + defs instead of calling `recordNRT`; clock class gained `classvar score` and extensions `+ AppClock *sched` (score time while the piece plays) and `+ ContiguousBlockAllocator findAvailable` (lowest freed block, not `choose`); `render(…, cache:, incremental:, report:)` records then calls `IncrementalMix` |
| `Sources/PondsideTiming/HandlerSync.swift` | engine: `e[\fireNow]` seeds each cue routine from its name in mockup mode |
| `Sources/PondsideCLI/main.swift` | `pondside mix --verbose` prints passes; summary line always |
| `Package.swift` | the `PondsideMixKernel` target, a dependency of `PondsideEngrave` |
| `Tests/PondsideEngraveTests/IncrementalMixTests.swift` | OSC round trip, bundle limit, meta parsing, plan on a synthetic score, two fallbacks, contributions, WAV round trip, and an sclang integration test (units = whole render, no-op renders nothing, an edit renders 2 units) |
| `docs/SUPERCOLLIDER.md` | "The offline render" rewritten (steps 5–8, "Rendering only what changed"); one placeholder line `TIMING_PLACEHOLDER` still to replace with measured times |

### How to reproduce

```sh
cd /Users/maestro/Documents/Coding/pondside2
~/.swiftly/bin/swift build --product pondside        # no Xcode here: swift test can't run (memory: local-test-limits)
S=<scratch>; cp -R ~/Documents/pondside_scores/as-the-wind3 $S/wind   # never render into the real test score
export PONDSIDE_MIX_CACHE=$S/mixcache
.build/debug/pondside mix $S/wind/score.ly --out $S/parts.wav --verbose
PONDSIDE_MIX_WHOLE=1 .build/debug/pondside mix $S/wind/score.ly --out $S/whole.wav
PONDSIDE_MIX_PLAN_ONLY=1 .build/debug/pondside mix $S/wind/score.ly --verbose   # the units, no audio
PONDSIDE_MIX_KEEP_PASSES=1 …                                                     # keep passes/<uuid>/ (unit.osc, in*.wav, out*.wav, scsynth.log)
PONDSIDE_MIX_DEBUG=1 …                                                           # log large unions with the rule that made them
```

Python helpers used while debugging (scratch, not in the repo): an OSC
reader (`osc.py`), a recording diff ignoring same-time order (`cmp.py`),
and a per-second RMS comparison of two WAVs (`compare.py`). They are easy
to rewrite; `OSCScore` does the same in Swift.

### Measured on the test score (debug build, a loaded machine)

- Spike: scsynth alone ≈ 71 s of a 94 s mix; the 14 `~withFx` chains ≈ 36 s,
  the 16k `slapSynth` notes ≈ 16 s. Running 6 scsynths at once roughly
  halves each one's speed (4 performance + 6 efficiency cores).
- Plan: 97 units (cue windows of notes, one unit per chain, glide and LFO
  control units, live effects, master, mockup).
- Recording 9.5–10.5 s, planning ≈ 3.2 s, keys and final sum ≈ 3.4 s.
- No-op re-mix: 0 rendered, **16 s** (against ≈ 90 s for one pass).
- An edit to one pattern's effect setting: 1 unit rendered, ≈ 20 s.
- Cold render by units: 185–256 s against 75–90 s for one pass. Each pass
  runs to the end of the piece and pays startup; see "Open issues".
- Loudness, units against one pass (before the completion fix):
  -20.98 dB against -20.69 dB overall, 5 seconds of 404 off by > 3 dB
  (269–278 s, the flute recording below).

### Bugs found and fixed on the way (worth knowing)

- `Score.new` adds its own `/g_new 1 0 0` first: tags start with an extra `p`.
- Rule f (sources of a cue window together) chained through glides that
  rule a had joined across cues: restricted to nodes still alone.
- Chain merging needed only "B is A's only consumer" (B's other producers,
  its controls' glides, don't matter).
- `slapSynth` picks its sample buffer with a computed index: such a buffer
  input now means "this pass loads every buffer"; only LocalBuf/FFT chains
  are ignored (`l` in the trace). Before this the chains' input was silent.
- Recordings weren't reproducible: `{…}.defer(n)` and `Pbus`/`Pfx` cleanup
  ran on wall-clock AppClock, and `ContiguousBlockAllocator` reuses a freed
  bus with `choose`. Both overridden in the render (see PatchRender).
  Same-time messages still come in varying order (cleanup from an
  IdentitySet): keys sort messages of one time and rank ids.
- Cache dirs were keyed by the output path: now by the patch.
- A synth started from `Buffer.alloc`'s completion message (the flute
  recorder, `~record`) was invisible to the planner: completion messages
  are lifted into events (`liftingCompletions`). Not yet verified on the
  score: a whole/units/no-op run was started for it (`whole.wav`,
  `parts.wav`, `parts2.wav` in the scratch folder).

### Open issues and next steps, in order

Done since the first handoff (verified on the test score copy):
- **The flute recording** (`~record` starts its synth from `Buffer.alloc`'s
  completion message, a blob *before* b_alloc's sample-rate argument) is
  lifted now; units and one pass match: 0 of 404 seconds differ by > 3 dB,
  -20.69 against -20.70 dB overall. A no-op re-mix is byte-identical.
- **An audible edit** (pb1's tail rt60 in cue 2) renders exactly 3 units
  (the chain, `pb_master`, `master_vol`): 21.7 s against ≈ 104 s one pass.
- **Phase 4**: the recording is reused while the patch's folder, the cue
  times/collections/timing beside the mockup, the mockup's size, sclang and
  the render script are unchanged (`PatchRender.recordingKey`; kept under
  `recordings/<key>/` with `problems.txt`, the newest 3 kept;
  `PONDSIDE_MIX_RECORD=1` forces a recording). No-op re-mix: 6.8 s.
- **Cache**: default cap 6 GB; trimming never removes what the current mix
  used. A cold render of the test score uses ≈ 3.8 GB.

- **Test bodies pass** in a probe (every assertion of
  `IncrementalMixTests`, the sclang one included: units = one pass to
  1.2e-7 with a nonlinear feedback effect, no-op renders nothing, an edit
  renders 2 units). The probe was a temporary executable target
  `MixProbe` (`Sources/MixProbe/main.swift`, the test bodies with a
  `check()` shim and `MixAudio.write` in place of the internal `PCM`),
  added to Package.swift beside `PondsideCLI` and removed again; not
  committed. `PatchRenderTests`' script assertions still hold (read, not run).
- **The mix is as long as scsynth's** (whole blocks through the end one).
- **Recordings are written aside and moved into place**, so a concurrent
  mix never reads half of one.
- Full `swift build` (app included) and `scripts/check-seam.sh` pass.

Next, in order:
1. **Tests**: the XCTest suite itself still hasn't run (no Xcode here). Run
   `swift build --build-tests`, `swift test --filter IncrementalMixTests`
   and `--filter PatchRenderTests` where Xcode is (or CI).
   `PatchRenderTests.testACueIsHeardAtItsTime` now uses the default mix
   cache (`~/Library/Caches/Pondside/Mix`); passing `cache:` a temp folder
   there would keep tests out of the user's cache.
2. ~~Cold render speed~~ done: a unit that reads no audio and writes no
   control bus (a cue's notes) renders only to 20 s after its last own
   message (`Unit.lastOwnTime`), again whole if its taps aren't silent
   (−120 dB) over the last 2 s. Cold render 61 s against 104 s one pass
   (was 148 s); loudness still matches (0 seconds off by > 3 dB). Not done:
   the same for units with audio inputs (an effect alive to the end), and
   trying `PONDSIDE_MIX_JOBS=4`.
   **Cache size** stays ≈ 3.7 GB per full mix: 44 whole-piece dense signals
   (each chain's output on the patterns' bus, everything on the output bus)
   at ≈ 77 MB each. An edit adds only its units. Storing contributions as
   int24 would save a quarter, if needed.
3. ~~Planning and keys~~: release build plans in 0.4 s. Input hashes are
   remembered by their producers' keys (`inputs/`), and an output file that
   already holds the same sum isn't rewritten (`outputs/`). A no-op re-mix:
   3.7 s debug (3 s of it planning), under 1 s release. `inputs/` and
   `outputs/` hold tiny files and aren't trimmed. The plan could still be
   cached per recording key.
4. ~~Docs~~ done (SUPERCOLLIDER.md, API.md, TESTING.md).
5. Possible next work: Phase 6; caching the plan; shortening passes of
   effect units whose nodes ended; an agent's `until` check shares no units
   with the full mix (its end time is in every key).

### Known limitations (by design for now)

- Control buses read through a feeder are exact while their writer runs; a
  `c_set` on the same bus before the writer starts or after it ends is
  overwritten by the feeder.
- `SystemClock` scheduling isn't redirected (a primitive can't be wrapped).
- Placement against a synth of another unit becomes head/tail of that
  synth's group.
- Same-time messages are treated as unordered in keys; a cached unit may
  have been rendered with another order of them.

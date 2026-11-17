# Incremental Mix Plan

**Status (2026-11-17):** proposed, not started. This plan makes
`pondside mix` render only what an edit changed, and run the rest in
parallel. Today's render is described in docs/SUPERCOLLIDER.md, "The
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

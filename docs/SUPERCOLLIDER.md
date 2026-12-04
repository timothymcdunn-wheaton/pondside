# SuperCollider in Pondside

This document covers everything Pondside writes into, or expects from, a
piece's SuperCollider code:

- the patch it starts;
- how that patch is played live and rendered offline;
- the older quark file;
- what it takes to bring a patch written elsewhere into this shape: what
  Pondside migrates by itself, and what a person or an agent has to do.

CLI, MCP and file formats are in docs/API.md.

## Files

```
score.ly, *.ily             the score (the project's root)
renders/score.wav           the mockup: `pondside mockup`, after every good engraving that can change the sound (⌘⇧P plays it)
renders/score.mockup-key    what the mockup was made from (MIDI, cues, parts, settings): an unchanged key leaves the WAV and the mix alone
renders/score.cues          its cue times: seconds<TAB>bar<TAB>cue N
renders/score.mix.wav       the patch rendered against the mockup: `pondside mix`, after each mockup (⌘⌥P)
patch/score.scd             the patch: the composer's
patch/dependencies/pondside.scd   the engine: Pondside writes it and keeps it current
patch/dependencies/sc-lexicon.scd the SuperCollider Lexicon entries the patch uses: Pondside writes it (sc_lexicon_add)
patch/score.patch.md        the patch doc: outline rebuilt from the code, and notes on intent (the patch agent's memory)
patch/dependencies/…        the patch's own dependencies; resources it uses sit beside it in patch/
```

Names follow the score's root file (`quartet.ly` gives `patch/quartet.scd`,
`renders/quartet.wav`, …). `[supercollider] handlers = "path.scd"` in
`pondside.toml` names another patch.

## The patch

A patch is the composer's code with three things from Pondside. Its first
line contains `// @pondside patch`.

```supercollider
// @pondside patch for score.ly. Run each ( … ) block with ⌘↩, a line with ⇧↩.
(
~mode = \mockup;   // \mockup: the mockup plays and the cues fire on time; \live: the mic, you fire each cue
"dependencies/pondside.scd".loadRelative;
)

… the composer's code: SynthDefs, buffers, effects (on the performer: In.ar(~live)) …

// Cues: ~cue[\cueN] runs at cue N, as a routine (wait, fork and patterns work).
(
// @pondside cues
// @pondside cue cue-12 · bar 42 beat 1 · 133.333 s
~cue[\cue12] = { |cue|
	… the composer's code …
};
// @pondside end cue-12
)

// Run
~triggerCue.();      // cue 1 starts the piece; after that, each call is the next cue
~triggerCue.(12);    // start at (or jump to) cue 12: the cues before it run at once
~stop.();
```

**Running it.**
- **Mockup:** with `~mode = \mockup`, run the first block (it also loads the engine), your setup, and the cue block. Then `~triggerCue.()` starts the piece: the mockup plays, and every cue fires at its time. `~triggerCue.(12)` starts at cue 12 instead, with the cues before it run at once, so the music is in the right state.
- **Live:** `~mode = \live`. The first `~triggerCue.()` starts the piece at cue 1 (the mic becomes the live signal), and each call after that fires the next cue, typically from a pedal in a live-only block:
  ```supercollider
  (
  // @pondside live
  MIDIdef.noteOn(\pedal, { ~triggerCue.() });
  )
  ```
  `~triggerCue.(12)` catches up to cue 12.
- `~stop.()` ends the piece, and the routines and patterns its cues started. ⌘. does too.
- **⌘⌥P** in the score plays the rendered mix without running anything.

A block whose first line is `// @pondside live` runs live only; Pondside's
mix skips it. That is where windows, MIDI/OSC triggers and recording go.

After each mockup Pondside adds a stub for every new cue, unless the
composer has already written that cue's handler outside the markers. It
also updates each header line, and comments out (`//~ `) the handlers whose
cue has left the score; if the cue comes back, the handler is restored
exactly. Pondside never changes code between the markers, except that a
cue added with `q` before numbered cues renumbers the cues after it: their
blocks and every `\cueN` symbol in the patch are renamed with them (code
and all), and the new cue's stub goes in its place in score order, at
once rather than at the next mockup.

## Which SuperCollider runs

Pondside uses SuperCollider.app when it is installed (with the user's
Extensions and quarks), else the headless SuperCollider the installer
bundles in `/Library/Application Support/Pondside/Toolchain/supercollider`:
sclang and scsynth built without Qt (`scripts/installer/build-supercollider.sh`),
about 15 MB, linking only system libraries. It has no IDE and no GUI
classes (`Window`, sliders), which belong in `// @pondside live` blocks
anyway, and it runs with a config that leaves out the user's Extensions,
since those may need Qt. `PONDSIDE_SCLANG` or `pondside.toml`'s
`[supercollider] path` chooses another.

## What renders when

After a good engraving the app runs `pondside mockup`, then `pondside mix`,
but only as far as the sound can have changed:
- an edit only to `front-matter.ily` (the legend, the cover) runs neither;
- `pondside mockup` keeps a key of the MIDI, the cue times, the parts and
  its settings, and when it matches leaves `score.wav` (and `score.cues`)
  untouched: a graphic, a comment or a layout change costs one playback
  compile and nothing more (`--force` renders anyway);
- the mix renders only when the mockup, the cue times, the patch or a file
  it loads changed since the last mix (a failed mix tries again).

## The engine (`patch/dependencies/pondside.scd`)

Pondside writes the engine and rewrites it whenever it changes; don't edit
it. Its names are few, so it doesn't collide with a patch's own:

| Name | What |
|---|---|
| `~mode` | `\mockup` or `\live` |
| `~cue` | the handlers, by name: `~cue[\cue12]` (`"12"` → `\cue12`, `"FxSwell"` → `\fxSwell`) |
| `~live` | a mono audio bus, the live signal: the mockup (both channels summed, ×0.5) in mockup mode, `SoundIn.ar(0)` live. Effects read `In.ar(~live)` |
| `~triggerCue.(cue)` | no argument: cue 1 if the piece isn't playing, else the next cue. With a cue (`12`, `"12"`, `\cue12`): start there, or jump there. In mockup mode it restarts from that cue; live, it catches up through the cues not run since the last one. Going back fires just that cue |
| `~stop.()` | stops the clock (and with it every routine and pattern a cue started), puts the old default clock back, frees the source |
| `~pondside` | the engine's own state and functions, read by key (`~pondside[\play]`): the cue list (read from `../renders/<name>.cues`), the mockup buffer, the score's clock (a `TempoClock` whose beats are the score's seconds; it is `TempoClock.default` while playing), the source synth (`\pondsideMockup` or `\pondsideMic`) |

## The offline render (`pondside mix`)

After each mockup the app runs `pondside mix score.ly`, which writes an
sclang script (never saved) that does the following:

1. Replaces the server's address with a recorder. Every message is kept
   with the score time it was sent at: a bundle's latency is added, and
   anything not sent from the score's clock is placed at the last score
   time. The recorder answers `/sync`, `/done` and `/b_query` (from the
   sound file) as scsynth would, so `s.sync`, `Buffer.read(…, action:)` and
   `b.numFrames` work.
2. Marks the server as booted, with the mockup's sample rate
   (`s.sampleRate`). `s.boot` does nothing and `s.waitForBoot` runs its
   function. Like a remote server, `s.reboot` and `s.quit` only post a
   line.
3. Sets `thisProcess.nowExecutingPath` to the patch, so `"x.wav".resolveRelative`
   finds files beside it.
4. Runs the top-level blocks one at a time, as a person runs them, except
   `// @pondside live` ones. After each block it pauses, so the block's
   deferred work (a `waitForBoot` body, a fork) happens before the next one,
   and it sets `~mode = \mockup`. During setup, `s.sync` returns once setup
   goes quiet, as a real sync returns only after the server has done
   everything sent before it (so a buffer loader's `onComplete` has run).
   The piece starts (`~triggerCue.()`) only when no sync is waiting and nothing
   has been sent for 0.2 s.
5. Plays the score on the render's own clock (`PondsideRenderClock`,
   loaded from the render's own include path, alongside the user's). Its
   beats are seconds (tempo 1), and it runs every scheduled task in time
   order, same-time ones in the order they were scheduled, as fast as it
   can. So `wait`, patterns, and code timed by `thisThread.seconds` (glides,
   swells, LFOs) all follow score time, and the piece renders in seconds.
   The engine takes it with `~clock = ~renderClock ?? { TempoClock(…) }`. An
   older engine without that line gets its TempoClock run a million times
   faster instead; there `thisThread.seconds` barely moves, so code timed by
   it stays at its start. `pondside patch --fix` replaces such an engine.
   While the piece plays, what is scheduled on `AppClock` (`{ … }.defer(10)`,
   `fork(AppClock)`, the cleanup `Pbus` and `Pfx` do with `defer`) runs on
   the render's clock too, in score seconds, as it would live.
6. Makes every render of the same patch the same. Setup runs with a fixed
   random seed, and the engine seeds each cue's routine from the cue's name
   in mockup mode (live, nothing is seeded), so `rrand`, `Pwhite` and the
   like repeat; an edit to one cue leaves the others' numbers alone. A freed
   bus or buffer number is reused lowest first: sclang's allocator would
   pick one at random. Each scsynth pass starts its random generators from
   the same seed, so `TRand`, `LFNoise` and `GrainBuf` jitter repeat too.
7. At the mockup's end + 5 s, writes the recorded messages to an OSC
   score, in the order they were sent, with what the incremental mix needs
   beside it (`meta.txt`): the cue times, when each bus was allocated and
   freed, which messages setup sent, and for every SynthDef the buses,
   buffers and nodes its UGens reach. Every SynthDef goes to a `.scsyndef`
   file, and a `d_recv` the patch sent itself is loaded from a file with
   `d_load`, because a def's bytes in a bundle can exceed sclang's packet
   limit. Bundles that share a time are split at about 8 KB.
8. Pondside renders the score (`IncrementalMix`, below) into
   `score.mix.wav`. The output replaces the old mix only when the render
   finishes; a score that can't be written fails the render, and the last
   good mix is kept.

### Rendering only what changed

The score is cut into units, each rendered by scsynth in a pass of its own
(docs/INCREMENTAL_MIX_PLAN.md has the design):
- **A unit** is the nodes of one cue's window that read no audio bus (a
  cue's notes, all patterns together), an effect chain with what feeds
  only it, or any other node with what it can't be rendered apart from:
  the writers of a control bus, the users of a buffer some node writes, a
  node and the nodes it pauses or frees. The mockup is a unit alone.
- **A pass** plays the unit's nodes with their messages at their times.
  Feeders put on each bus the unit reads what the units before it wrote
  there (the cached sum), and taps record what the unit adds to each bus
  another unit, or the output, reads. A `ReplaceOut` (a master volume, an
  effect in a `Pfx` chain) starts a new version of its bus, so what is
  written before and after it are kept apart. A control bus is cached
  whole, once per block, a block late for readers placed before its writer.
- **The cache** (`~/Library/Caches/Pondside/Mix/<patch>/`, at most 4 GB,
  least recently used first out) keeps each unit's contribution under a key
  of its messages and of what it read, so a unit renders again only when
  its own messages changed or what it reads changed while it plays. A
  change that doesn't change a unit's sound (a setting of a paused effect)
  stops there. Undo re-mixes from the cache.
- **Passes run at once**, half the cores by default
  (`PONDSIDE_MIX_JOBS=n`). A pass whose defs use no plugins from outside
  SuperCollider's own loads only the core plugins (a VST host or
  sc3-plugins costs scsynth 0.4 s at start).

The score renders whole in one pass, as before, when it can't be cut:
a bus index computed inside a SynthDef (other than an index into a bus
the patch allocated), a def sclang has no graph for, a reader placed
before a writer of the same bus, nodes moved with `n_before`/`n_order`.
`pondside mix --verbose` names the reason, and lists each pass with its
time; `PONDSIDE_MIX_PLAN_ONLY=1` prints the units without rendering,
`PONDSIDE_MIX_WHOLE=1` renders in one pass anyway, and
`PONDSIDE_MIX_KEEP_PASSES=1` keeps each pass's score, feeds and taps.

What the render does about errors and what it can't hear:

- **An error before playback starts** (in setup) fails the render, and the
  last good mix stays.
- **An error in a cue** stops that cue only, as it would live; `pondside
  mix`, the MCP `mix` tool and `patch_check` list these errors.
- **A cue that calls `~stop.()`** ends the electronics there.
- **Not heard in the mix:**
  - code timed by `SystemClock`;
  - raw OSC (`sendRaw`);
  - `// @pondside live` blocks;
  - loose lines.

On the test score (a six-minute piece, fourteen effect chains, 16,000
notes; debug build), one pass takes about 104 s. By units, the first render
takes about 60 s (passes run at once; a cue's notes render only until 20 s
after their last message, longer if they still sound then); a
re-mix with nothing changed 7 s (the recording reused, nothing rendered);
an edit to one pattern's effect setting 22 s (sclang records again, three
units render: the chain, the patterns' master, the master).
- **The recording is reused** while nothing sclang reads changed: every
  file in the patch's folder (by size and date), the cue times, collections
  and timing beside the mockup, the mockup's size, sclang. A note edit that
  keeps the mockup's length doesn't run sclang. A file the patch loads from
  outside its folder isn't watched (`PONDSIDE_MIX_RECORD=1` records anyway).

## Parts the MIDI can't play (improvisations)

`\improvisation 1 { … }` (playback.ily, or the older workflow's own
`\improvMark`) is silent in the MIDI and marks `improv 1` and `improv end`.
`pondside mockup` (the app runs it after every engraving) fills those
passages in one of two ways:
- **Recordings:** for "improv 1" it uses `improv1.wav` (also `improv 1.wav` or
  `improv-1.wav`). It looks in `[audio] parts`, else in `improv/`,
  `resources/improv/`, `parts/` or `resources/parts/` beside the score (or the
  same folders in `patch/`). The
  recording starts at the mark. If it runs on, it fades out 0.3 s before the
  next mark of its kind ("improv end", "improv 2"). It is resampled if its
  rate differs, and a mono file plays in both channels. With parts, the
  mockup is written as 32-bit float.
- **A script:** `[audio] hook = "improv/render_improvs.scd"`. Pondside runs
  `sclang hook score.wav marks.txt out.wav partsDir` (the `export_piece.sh`
  convention), where `marks.txt` holds the `[audio] hook-marks` marks
  (default `improv`) as `seconds<TAB>bar<TAB>text`. The script writes the
  mockup with the parts in it to `out.wav` and may write each part to
  `partsDir`. If it fails, the mockup command fails with the script's last
  output.

Either way, the patch's mix (`score.mix.wav`) and ⌘⇧P hear them, because
both play the mockup.

## The patch agent

A request at a point in the score about the electronics goes to the patch
agent: ⇥ from the lens's request line (lens → score request → patch
request → lens), or Edit › Ask the Patch Agent… (␣ e p). It runs like the
score's agent (Claude Code, opencode or Codex, chosen in Settings), in a
conversation of its own kept between requests (␣ e N starts a new one), with
its MCP server in the patch role (`pondside mcp --role patch`): it sees the
patch tools only and can edit only the patch's `.scd` files.

What it is given, in the first message (`patch_context`):
- the cue at or before the point (the cue itself when a cue is selected;
  the point's bar, moment and seconds are the engraving's, from the timing
  dump's rows for what is written there, spacers included, never counted
  from the source),
  its handler (`~cue[\cueN]`) numbered as in the file with its `file` and
  lines (between the markers, indented or not, or written outside them),
  and the cue's window until the next cue;
- what the handler touches: the SynthDefs, patterns, buses and functions
  it names, with their code when short;
- the pitch collections around the point (pitch classes and MIDI notes);
- the patch doc, every cue, and the SuperCollider Lexicon, one line per entry.

What it does (skill `sc-patch-editing`): one `edit` of the handler (no
reading first), `sc_lexicon_add` when it needs an entry, `patch_check` with
the cue (the patch's code run in sclang only, below), then `patch_note` on
what it changed. Its reply is one line. The app renders the mix when the
request ends. ⌘Z (␣ e z) restores the patch files the request changed; the
mix re-renders either way.

### How the patch agent checks its work

The agent never renders audio. `patch_check` runs the same script as the
mix (steps 1–5 above: the patch's blocks in mockup mode, then the piece on
the render's clock with the server replaced by a recorder), stops at the
end of the cue's window (or the piece's end without a cue), and writes the
recorded messages as text instead of handing them to scsynth
(`PatchRender.runCode`). Nothing is synthesised, so a check takes seconds
however long the piece is: 7–9 s on a five-minute piece where the audio
check took 45–95 s. It returns:

- **Errors**: blocks that failed in setup and cues that failed, as the mix
  reports them.
- **Posts**: what the patch printed, in setup and in the piece, each line
  under the cue it was posted in (the render's clock posts a mark as it
  passes each cue's time). The agent sees a value by posting it
  (`("DIAG " ++ x).postln`) and checking once.
- **Server activity in the window, per SynthDef** (`PatchActivity`), from
  the messages the patch sent, whatever its structure: synths started with
  the range of each control; synths still running from before (gated ones
  not released; ungated ones of a SynthDef that started at most 8, such as
  effects and drones, until freed); released (gate 0) or freed in the
  window; controls set on them; the SynthDefs that stopped before the
  window; control buses set with `c_set`/`c_setn`/`c_fill`. The class
  library's own routing synths (`system_link_*`, from Pbus and Pfx) are
  counted, not listed.

The agent stops when the report shows its change (the synths it meant
start, with the values it set) with no errors. When the request ends, the
app renders `score.mix.wav` if a patch file changed (and after a
migration), as it does after every mockup. A render that fails shows in the
SuperCollider pane's status, as before.

What the report can't say: anything about audio. There are no levels, so
masking and balance are judged from counts and controls, and how long a
synth without a gate lasts is decided by its envelope inside scsynth. Code
the mix doesn't hear (above) isn't in the report either.

**Going back to audio checks.** Until 2026-11-12 `patch_check` rendered
audio to the end of the cue's window and reported RMS and peak levels of
the mix and of the electronics alone, and agents had a `mix` tool. Agents
repeated those renders to chase levels (one request took seven checks,
about seven minutes, for a level the numbers couldn't explain). That check
is kept in `Sources/PondsideBridge/MCPServer+AudioChecks.swift`. Start the
app (or `pondside mcp`) with `PONDSIDE_AGENT_AUDIO_CHECKS=1` to use it
again: `patch_check` renders and reports levels, the `edit` tool says so,
and both roles see `mix`. The prompts and skills keep describing the sclang
check; reverting the commit that added `MCPServer+AudioChecks.swift`
restores their wording as well.

**The patch doc** (`patch/score.patch.md`) is its memory: an outline of
every SynthDef, pattern, proxy, bus, buffer, function, cue handler and live
block with `file:lines`, rebuilt from the code whenever it is read, and a
note on intent under each, kept across rebuilds. A note records its code's
hash and is flagged stale when that code changes. It is plain Markdown:
read it, and edit the notes, as you like. The format is in docs/API.md.

## The SuperCollider Lexicon

Effects and pattern parts a patch can use, in
`Sources/PondsideLexicon/Core/SCLexicon/entries/<id>/` (`entry.toml`,
`impl.scd`, `README.md`); a project adds its own in `SCLexicon/entries/`
beside the score. `sc_lexicon_add` writes the entries a patch uses, and what
they require, into `patch/dependencies/sc-lexicon.scd` (its second line
lists them: `// @pondside sc-lexicon reverb cloud …`) and loads it after
the engine. Don't edit that file: copy an entry into the patch to change it.

| Kind | In SuperCollider | Entries |
|---|---|---|
| effect | `\lx_<name>`: an insert on a pattern's bus (`Pfx`, `Pfxb`, `~lx[\withFx]`), reads and replaces `out`; `\lx_<name>_mono`: reads a mono bus `in` (`~live`), writes stereo to `out`. Both take `mix`, `amp`, `gate`, `release` (tails ring on after `gate 0`) and the effect's params | `lpf`, `drive`, `ring-mod`, `decimate`, `feedback-delay`, `fdn-tail`, `reverb`, `granulator` |
| synth | `\lx_<name>` | `grain` |
| pattern | `~lx[\<name>]`, a function | `pitches` (a collection's notes in a range), `glide` (a value over seconds, then held), `density` (`\dur` from one rate to another), `cloud` (a grain Pbind on a collection), `with-fx` (a chain of effects on a pattern) |

```supercollider
// cue 12: the flute through a reverb, a cloud on the chord thickening over 20 s
~verb = Synth(\lx_reverb_mono, [\in, ~live, \mix, 1, \room, 0.9], addAction: \addToTail);
~cloud = ~lx[\withFx].(~lx[\cloud].([0, 3, 7], ~lx[\glide].(2, 30, 20)), [[\reverb, (mix: 0.4)]], 6).play;
// cue 14
~cloud.stop; ~verb.release(4);
```

## Opening a patch in the SuperCollider IDE

Every `sclang` started from SuperCollider.app registers with macOS as
SuperCollider.app. That includes the SuperCollider pane's interpreter, each
mix render, and any stuck one. While one runs, a double-clicked `.scd` goes
to it and fails ("SuperCollider cannot open files in the Plain Text
format"). SuperCollider ▸ Open in SuperCollider IDE (␣ s v) launches the IDE
itself with the pane's file (else the patch), which works either way. A
second IDE hands the file to one already running. From the Finder, quit the
pane's interpreter first, or use the IDE's File ▸ Open.

## The quark file (older)

Before patches, Pondside wrote a handler file for the Pondside quark
(`sc/Pondside`):

```supercollider
p = Pondside("/path/to/folder", "score");
p.on(\cue12, { |cue| … });   // between the same // @pondside markers
p.play;
```

`pondside handlers` still keeps such a file in step: `p.on` stubs, and the
`p = Pondside(…)` line if it's missing. It isn't rendered into a mix, and
`pondside patch --fix` converts it.

## Migrating an existing patch

Pondside's standards for a patch:

1. Its first line has `// @pondside patch`, and it is `patch/score.scd` (or the
   file `pondside.toml` names).
2. It has the mode, engine (current), cue and play sections.
3. Its own names don't collide with the engine's.
4. The performer's sound comes from `In.ar(~live)`, not a hardware input.
5. Everything the piece needs is in `( … )` blocks; nothing that matters is
   in loose lines.
6. What happens at a moment of the piece happens in that cue's handler, not
   in a timeline started at setup or by `SystemClock`/`AppClock`.
7. Cues are fired by the engine (in mockup mode) or by `~triggerCue`
   (live), whatever the trigger: a MIDI pedal, OSC, a key or a button.
8. Windows, triggers' setup and recording are in `// @pondside live`
   blocks.
9. There is no second timing pipeline: no `piece.cues`, `export_piece.sh`
   or `lily_timing.py`. Pondside writes the cue times, and the engine fires
   the handlers.

These rules also apply to the files the patch loads (`"x.scd".resolveRelative.load`,
`loadRelative`, `load("…")`, followed recursively, outside live-only
blocks), because their code runs in the mix too. The audit reports their
lines as `dependencies/x.scd:12`. Migration puts its marks in them, as
comments only, and keeps each one first as `.before-pondside.scd`.

Before assessing those rules, Pondside checks matching `()`, `{}` and `[]`
with a stack over the SuperCollider tokens. A missing or incompatible closer
is reported as a syntax issue, naming the opening line and expected closer
(and the incompatible closer's line, when present). Brackets in strings,
symbols, characters and comments are ignored; unterminated quoted text and
block comments get their own diagnostics. This is a structural check, not a
complete SuperCollider parser; sclang still diagnoses other syntax errors.

Syntax issues in the main patch or a required dependency take precedence over
migration findings. The app offers **Open Source** at the offending line,
without an agent picker or a refactor action. Migration does not rewrite,
annotate, move or back up malformed files. Repair the syntax, then use
**File → Make Patch Pondside-Ready…** to run the normal checks again. Source
cannot always determine which same-kind closer was omitted; diagnostics name
the unmatched opener found by the stack and never insert a guessed closure.

### What Pondside does by itself

`pondside patch --fix`, the MCP tool `patch_migrate`, and the app's
refactor dialog (`PatchMigration.migrate`) do the following:

| Standard | Change | Safe because |
|---|---|---|
| 1 | The patch moves to `patch/<name>.scd`, with every file and folder it refers to by a relative path (`"dependencies/x.scd".loadRelative`, `"resources/y.wav".resolveRelative`); a folder that is already there is merged. Paths to what stays (the score's own files, anything outside the folder) gain a `../`. The original is kept as `patch/<its name>.before-pondside.scd` and leaves the root; old renders beside the score (`<name>.wav`, `.cues`, `.mix.wav`) move into `renders/`. | Every path still points where it did. |
| 1, 2 | The composer's code stays as it is. Pondside adds a header, a first block (`~mode`, and the engine's load line) on top, and the cue block (a stub per cue) and run lines at the end, and writes the engine to `patch/dependencies/pondside.scd`. | Nothing is removed; the code runs after the engine is loaded, as it would have run alone. |
| 1, 6 | Quark handlers (`p.on(\x, { … })`) become `~cue[\x] = { … }` and move into the cue block. `p = Pondside(…)`, `p.play` and `p.stop` lines are commented out. | The handler function is the same. |
| 3 | The composer's environment variables with the engine's few names (`~mode`, `~cue`, `~live`, `~triggerCue`, `~stop`, `~pondside`) are renamed (`~stop` → `~myStop`). The renames are listed. | It is a whole-token rename. |
| 4 | `SoundIn.ar(0)` becomes `In.ar(~live)`. | Live, `~live` is input 0, so nothing changes; in mockup mode it hears the mockup. |

The render itself takes care of `s.boot`, `s.waitForBoot`, `s.sync`,
buffer actions and relative paths (above), so none of these needs
migrating.

### What a person or an agent does

`migrate` puts a `// pondside: …` comment on each line it can't fix, and
the audit doesn't report a marked line again. The `sc-patch-migration`
skill (MCP prompt; `/mcp__pondside__sc-patch-migration` in Claude Code)
covers each kind:

| Mark | Why it can't be automatic |
|---|---|
| defines something but only runs by hand (a loose `SynthDef`, buffer, `~x = …`, `.load`) | Whether it's setup or a leftover is the composer's intent. Loose test lines that only call or set things (`~pb1.set(…)`) are fine and aren't reported. |
| assigns an engine name (in a patch or a loaded file) | Renaming inside loaded files touches code shared beyond the patch, so it's left to the agent. |
| a second timing pipeline | What depends on the old cue file has to move to the handlers. |
| starts when its block runs (`.play`, `fork` at setup) | A drone meant to sound from the start is right as it is. A timeline has to be split at the score's cues, which means knowing which event belongs to which cue. |
| timed by `SystemClock`/`AppClock` | Absolute times have to become cue-relative waits, so a time must be mapped to a cue. |
| a trigger (MIDI, OSC, keys, buttons) | What the trigger did (its own cue counter, a `switch`, a list of functions) must be mapped onto the score's cues. Usually this is most of the thinking, but only a few lines of code. |
| opens a window; records to disk | Moving code between blocks changes when it runs live. |
| reads another hardware input | Which input feeds `~live` is the composer's decision. |

### How much is automatic

The automatic part is the structure: where code lives, what it's called,
how the patch is played, rendered and kept in step with the score. That
covers the following patches completely, or almost:

- **A Pondside quark file:** all of it.
- **A patch already organised as setup blocks plus cue functions, with no
  timing of its own:** all of it apart from the cue mapping, which is
  usually re-pointing a list of functions to `~cue[…]`.

The manual part is timing: deciding when things happen relative to the
score. For the common kinds of hand-written patch:

| Kind of patch | Automatic | Left |
|---|---|---|
| Quark handler file | 100% | — |
| Setup blocks + cue functions fired by MIDI/GUI | structure, names, inputs: most lines | mapping the trigger to `~triggerCue`/`~cue[…]`, moving GUI/MIDI into live blocks: few lines, some thought |
| One big timeline (`Routine { … 10.wait; … }`) | structure, names, inputs | splitting the timeline at the score's cues: most of the musical work |
| Fixed media plus a few live effects | structure, inputs | the playback start, as a cue |

An agent with the skill does the manual part in one pass. It asks only
when the score has fewer cues than the patch, or when a time could belong
to two cues.

### In the app

When a score opens, Pondside checks its patch, or, if there isn't one, the
folder's likeliest `.scd` (the most `SynthDef`, `Synth`, `.play`, `p.on`,
`Buffer.` and `waitForBoot`). A starter nobody has edited yet doesn't hide
a custom patch. If anything isn't to standard, a dialog lists what
Pondside does itself and what needs an agent:

- **Refactor with Claude Code** (or opencode / Codex) migrates the patch, then runs
  the agent unattended in the score's folder. The status bar shows that it
  is working; ␣ f m stops it. When it finishes, a sheet shows the agent's
  summary, the time, the cost (Claude reports it), and the marks left;
  **Undo Refactor** puts the patch back as it was. The mix re-renders
  either way.
- **Refactor Only** does the automatic part. The command for finishing
  in the terminal (`/mcp__pondside__sc-patch-migration`) goes to the
  clipboard.
- **Not Now** stays quiet until the file changes. File ▸ Make Patch
  Pondside-Ready… (␣ f m) asks again at any time.

Pondside ▸ Settings… (⌘,) chooses the agent:
Automatic (the first installed: Claude Code, then opencode, then Codex),
Claude Code, opencode, Codex, or Off. It looks on the login shell's PATH
and in the installers' usual locations. Codex uses the installed CLI's
existing authentication (`codex login`); it does not ask for an API key in
Pondside. Install Codex separately if it is marked not installed.

The refactor sheet also has an Agent dropdown. It starts with Use Settings,
lets you choose any installed agent or No Agent, and applies that override
only to this refactor. The Refactor button updates to name the selected
agent; Refactor Only skips the agent. The global Settings choice is unchanged.

The unattended run (`AgentRun`; also `pondside patch score.ly --fix --agent
auto|claude|opencode|codex`):

| | Claude Code | opencode | Codex |
|---|---|---|---|
| Command | `claude -p … --output-format stream-json --verbose` | `opencode run --format json --dir <folder> --auto --title Pondside …` | `codex exec --json --ignore-user-config …` |
| Editing | Pondside's checked MCP edit tool; native read/search only | Pondside's checked MCP edit tool; shell, web, subagents and native edits disabled | Pondside's role-scoped MCP edit tool; native sandbox read-only, shell/web/subagents disabled |
| Result | final result and reported USD cost | final step text | final agent message and explicit thread ID |

Codex runs one process per turn and continues lens requests with
`codex exec resume <thread-id>`; it never resumes an unrelated last session.
Stopping/closing a request terminates that exec, and New Conversation drops
the thread ID. Codex's own config, including the score folder's
`.codex/config.toml`, is not loaded (Pondside's setup is all `--config`), so
the two notices every exec prints (the folder's configuration is untrusted;
reading stdin) are left out of Agent Log. Trusting the folder would merge
that file's MCP servers into the run. JSONL events supply activity and errors to Agent Log. The
per-run configuration isolates Pondside's MCP server from unrelated user
servers while retaining CLI authentication. Official protocol reference:
[Codex non-interactive mode](https://developers.openai.com/codex/noninteractive).


The prompt contains the sc-patch-migration skill itself, so nothing
depends on slash commands working without a person. It tells the agent not
to ask questions, to keep the code and the mark when something is the
composer's call, and to loop: `patch_audit` lists what is left (findings
and marked lines, loaded files included), and `patch_check` without a cue
runs the patch's code through the whole piece in sclang and returns its
errors. The agent is done when both are clean; the app then renders the
mix.
Its final reply is at most three short lines.

The skill steers cue mapping towards one place per cue. Each old cue's
body moves into its `~cue[\cueN]` handler, and the old cue list, its
runner and its cue-time loading are deleted, rather than left behind a
dispatcher (`~cue[\cue3] = { ~myCue.(\cue3) }`). The agent's MCP server is the app's
own `pondside`, given by absolute path. For opencode, which reads
`opencode.json`, the app puts that `pondside` first on the agent's PATH.

On the custom patch in the tests (a waitForBoot setup, a timeline started
by hand, a cue window, a MIDI pedal, a SystemClock call, `s.record`),
Claude Code took 66 s and $0.51. It folded the setup into a block, moved
the timeline into cue 1 as waits, pointed the window and the pedal at
`~triggerCue.()` (then called `~next.()`), and moved them, the second input and recording into a live
block. The patch rendered with no marks left.

An MCP server can't make an agent run a skill. It offers the skill as a
prompt, which Claude Code shows as the slash command above, and its
instructions point agents at the skill when they see `// pondside:` marks.

## Performance initialization contract

The complete performance contract is also served to agents as
[`pondside://patch-contract`](pondside://patch-contract). Every patch edit,
including general requests, must preserve it. The main file starts with a
usage comment: execute the main block once, then call `~triggerCue.()` for
live cues. The `// @pondside init v2` block configures `s.options`, calls
`s.reboot`, and registers `s.waitForBoot` from the reboot callback. All
required preparation is inside that boot routine: mode, dependencies,
buffers, buses, SynthDefs, Pbinds, cue functions and startup synths. The
routine synchronizes server work before printing `PONDSIDE_PREPARED`.
No second required block or loose setup line is allowed. Optional IDE UI
may live in an explicitly live-only block; the exported player evaluates
only the main initialization block and has no Qt.

`~mode = ~pondsideMode ? \live` respects the renderer's `\mockup` override
and the player's `\live` override. The offline clock runs the same
preparation directly without rebooting a physical server. Preserve
`~renderClock` and the generated engine; do not add another cue clock.

Except for the mockup in `renders/`, all sound files must be under the
main patch's `resources/` directory or under
`Platform.userAppSupportDir +/+ "sounds"`, including child directories.
Use `~resources` or `~sharedSounds`; dependencies share those roots.
Desktop, Downloads and application-bundle sample paths are unsupported.
MCP edits validate the changed patch and loaded dependencies before an
atomic write. Editor drafts that violate the contract remain in the
editor and are not saved over the working patch.

### General requests and deployment

Edit → Ask Agent (Command-Shift-A) accepts a project-wide request or a
selected `.ly` / `.scd` file. Score and patch conversations retain their
respective MCP roles and receive the full contract reference. Its Both tab
runs the score's agent first and, once the change is engraved (new cue
times), the patch's agent with the same request and the score agent's reply
(`score_agent_reply` in its context); one ⌘Z restores both sides.

SuperCollider → Deploy Patch (␣ s p) is one sheet
(`PerformanceDeploymentSheet`) that stays open throughout: saved builds or
a repository name, then a working page (a note bouncing on the pond,
rippling at each landing; still under Reduce Motion) naming each stage
`PerformanceDeployment.prepare` reports, then the review in the same window.
Its first page deletes one saved build (trash) or all of them
(`PerformanceDeployment.delete`: the build folder and the copy its player
made in `Pondside Performances`; a published release is untouched).
Preparation builds a small AppKit app
using the same headless SuperCollider runtime as Pondside, vector score
system cards and derived cue timing; its icon is Pondside's own, in its green and teal, with a
play badge (`icons/PlayerIcon.png`, shipped as
`Sources/PondsideUI/Performance/PlayerIcon.icns`). It prepares the app and separate
`resources.zip` / `sounds.zip` release archives locally for review. The
review offers Publish Release, Run Locally and Done; publishing shows its
stages on the same working page and returns to the review. Builds are saved
under `~/Library/Application Support/Pondside/Deployments`; Deploy Patch
lists saved builds so the same tested version can be published later.
Publish Release opens GitHub's browser/device sign-in when needed, creates
the repository, pushes source files and uploads the release. Credentials
stay with gh and the system credential store. Publication checkpoints let
an interrupted push/upload resume without rebuilding. Reassigning publishing
metadata updates the signature, while preserving executable code.

The downloaded ZIP contains a self-contained `.app`: unzip and open it
anywhere, with no installer, admin access, Pondside, SuperCollider installation
or developer tools required. Sound files go into the user's Application
Support directory rather than modifying the signed app. Pondside bundles a
precompiled player so preparing a deployment from the packaged editor also
requires no compiler. Each player uses an independent audio-server port so
local testing does not reboot the editor's server.

SuperCollider extensions travel inside the app (`PerformanceExtensions`).
Preparation finds the package defining each class the patch and its
dependencies use, in the user's and the system's Extensions and the
include paths of the user's `sclang_conf.yaml` (quarks), skipping classes
the bundled class library defines. It follows what those packages use in
turn: sclang won't compile a class library with a missing class, so
JoshUGens (for `PV_Freeze`) brings RMEQSuiteUGens (`RegaliaMitraEQ : RMEQ`).
A package is the folder holding a `classes` folder, else a class file's
own folder (`SC3plugins/DEINDUGens`). Classes, plugins and licences are
copied to the app's `Extensions` (not help, examples or supernova builds),
so they are in the published sources too. The player compiles only its
class library and these, and starts scsynth with `ugenPluginsPath` set to
its built-in plugins and these (the built-in ones alone when it bundles
none): the tested versions always run, and the performer's own extensions
can't clash. A class reached only by name at
run time (`\JPverb.asClass`) is not found; mention the class in the patch.

On every launch, the player checks its bundled sound inventory against
project resources in its writable Application Support project and shared
sounds under SuperCollider's Application Support `sounds`. Existing regular
files of the expected size need no installation or network request. Missing
or truncated files are restored before initialization. A saved local build
can restore them from its adjacent sound archives; a downloaded app fetches
only the required archives from the latest GitHub release. Healthy files
are left untouched. No first-run flag can conceal a deleted sound. The first cue starts
the on-screen elapsed timer. Space / Right Arrow advances cues; Left Arrow
returns to the previous cue. The window uses Pondside's Theme (copied into
the player as `Palette`, since it builds alone): a chrome header with the
cue number on a solid accent tile, the clock, a status dot (amber while
preparing, accent when ready, red on failure), the title and "Cue n of
m" over a hairline progress track. Two adjacent systems remain visible on
off-white cards, ink unaltered, following the current cue and its elapsed
score time, capped at the next manually triggered cue; an accent rule marks
the sounding one.

The player has the standard application and Window menus, so ⌘Q, ⌘H, ⌘W,
⌘M and ⌃⌘F work. Before booting it brings the default input to the output's
sample rate through Core Audio (else the output to the input's): scsynth
refuses mismatched rates and won't change an input another app is using.
When Core Audio refuses both, and when scsynth still reports a mismatch,
an alert says what to do and opens Audio MIDI Setup. A failure shows one
line in the header and the explanation in an alert, with SuperCollider's
output in a scrolling log inside it, never drawn behind the score.

Each release also serves performers without a Mac. `<Name>-patch.zip`
holds the project files the app runs (the patch, its dependencies, the
extracted initialization block, and the cue times and collections from
`renders/`) plus `perform.scd`, a Qt cue window with the app's keys that
loads the initialization block and turns Ready when it prints
`PONDSIDE_PREPARED`. The repository's `README.md` offers both downloads,
and `SUPERCOLLIDER.md` explains installing SuperCollider and the patch's
extension packages on Windows, Linux or macOS, where `resources.zip` and
`sounds.zip` are extracted, and how to perform with or without the
launcher. Both are written from `guide.json` in the build, so assigning a
publishing account rewrites their links without rebuilding. Builds saved
before the patch archive existed publish as before, app only.

The direct release download is written in `front-matter.ily`
(`%% @pondside performance-url`), with the guide's address beside it
(`%% @pondside performance-other-url`); the cover prints both links on one
line. Score Setup → Cover Page can hide the printed links while retaining
the addresses.
Exported apps are ad-hoc signed; use a Developer ID and notarization for
unrestricted distribution. The runtime and upstream license notices are
included with each app. Private repositories are not offered because a
performer's app downloads release assets without GitHub credentials.

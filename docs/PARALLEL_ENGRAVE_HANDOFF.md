# Handoff: faster canvas engraving (parallel page ranges)

**Status (2026-11-25):** Phase 1 is partly done (one kit change, uncommitted
before this handoff, now committed with this doc). Phase 2 is designed and
its Scheme approach has been tested once by hand. No Swift has been
written. Nothing has been merged.

- **Worktree:** `/Users/maestro/Documents/Coding/pondside2`
- **Branch:** `agent/parallel-page-engraving`
- **Base:** `c95d490` on `claude/gifted-franklin-xv9ztm`
- **Plan the user approved:**
  `~/.claude/plans/is-it-possible-to-vivid-gray-of-b663a463-58f7-45db-95f6-c4a03206c828.md`
  (Phase 1 cheaper Scheme, Phase 2 parallel page-range compiles, Phase 3
  optional single-page re-engrave). Summary below, so the plan file isn't
  required.
- **How the user wants it done:** with the `worktree-task` skill. Finish in this
  worktree, validate, then `git merge --no-ff` into
  `claude/gifted-franklin-xv9ztm` and remove the worktree and branch. Never
  push.

## Why

On the user's test score (`~/Documents/pondside_scores/as-the-wind3/score.ly`,
read-only: copy it to a scratch folder and never edit the original), each
edit re-engraves the whole score.
Measured on a scratch copy with LilyPond 2.26.0 (Homebrew), cold:

| Stage | Time |
|---|---|
| parse + interpret | ~2 s |
| layout | ~20 s |
| SVG output | ~17 s without fastSVG (the app has fastSVG) |
| flute staff only (electronics PianoStaff removed), layout | 1.3 s |
| only the last ~12 bars typeset (`showLastLength`, i.e. `skipTypesetting`) | **1.3 s total** |

LilyPond can't lay out incrementally, but this score's systems and pages are
fixed (`% pondside-structure v1 breaks=1`, the `\pondsideLayout` anchors).
So each page can be engraved on its own, with `Score.skipTypesetting` on
everywhere else, and the pages can run in parallel.

Timing caveat: the machine was heavily loaded during measurement (the user's
Pondside app and other agents' builds). Identical variants differed by up to
2×. Repeat any timing several times, or run `uptime` first.

## Phase 1: cheaper Pondside Scheme

**Done:** `Sources/PondsideLexicon/Core/Lexicon/kit/pondside-collections.ily`
now memoizes, per grob, `accidental`, `plain-head`, `heads-of`, `start`,
`head-x` and `head-stencil`. It uses a weak `hashq` table through the
`pondside-collection-once!` macro, placed just before `pondsideCollectionVoice`.
The macro has to come before the `\with`, because the `\with` captures the
procedures by value.

- **Gotcha:** on Guile 3, weak tables reject `hashq-get-handle`. Use
  `hashq-ref` with a sentinel.
- **Scratch result:** with the same change applied to a copy of the score's
  `lexicon.ily`, layout went from ~24 s to ~17 s, and all 9 SVG pages came
  out byte-identical to the unchanged output.
- **Not yet done:**
  - build and run the Lexicon tests (`LexiconTests` reads the kit);
  - confirm nothing pins the kit's text;
  - Pondside copies the kit into each project's `lexicon.ily` (see
    `Lexicon.swift`, `collectionsKit`), so check when existing projects get
    the new copy.

**Remaining cost, unresolved.** macOS `sample` and Guile statprof show most of
the layout time in `System::do_break_substitution_and_fixup_refpoints` →
`Side_position_interface::move_to_extremal_staff` →
`Staff_grouper_interface::get_extremal_staff` → `Axis_group_interface`
extents → `Grob::get_stencil`. That means outside-staff marks (metronome,
rehearsal or text marks) force every grob's stencil on the electronics staves
early, and those stencils are mostly interpreted Scheme. A second large share
is `System::post_processing`.

Bisecting under load was inconclusive. With the graphics voices, cue voice
and main electronics voice all removed, the cost was still 5–12 s against
1.3 s for no PianoStaff at all. Next things to try:

- remove `\RemoveAllEmptyStaves`, or the `elecDown` staff;
- remove `\omit TimeSignature` and the tick barlines;
- run this on a quiet machine.

Fix only Pondside-owned Scheme: the kits, and the `pondsideMeasure` and
`pondsideLayout` code that `StructuralMigration` writes. Report hot spots in
project files (`defs.ily`, `graphics.ily`) to the user and don't change them.

**Profiling harness (works):**

```lilypond
#(use-modules (statprof))
#(let ((orig ly:book-process))
   (module-define! (resolve-module '(lily)) 'ly:book-process
     (lambda args (statprof (lambda () (apply orig args)) #:display-style 'flat #:hz 200))))
\include "score.ly"
```

Its cumulative times are inflated by recursion, so rank by "self". For C++
frames, use `sample <pid> 12` while LilyPond is laying out.

Scratch copies of the score are in
`/private/tmp/claude-501/-Users-maestro-Documents-Coding-pondside/b663a463-58f7-45db-95f6-c4a03206c828/scratchpad/wind/`.
The `memo/` folder there has the memoized `lexicon.ily`, and the folder may be
gone after a reboot. To rebuild it, copy `*.ly` and `*.ily` from the test score
folder.

## Phase 2: parallel page-range engraving (not started in code)

Code facts gathered so far:

- **Canvas compile:** `ScoreDocument.engrave()` (`Sources/PondsideUI/ScoreDocument.swift`
  ~730) → `Self.compile` (~948) → `LilyPondEngraver.engrave`
  (`Sources/PondsideEngrave/Engraver.swift`). That goes through the single
  `LilyPondDaemon` (an actor, one process, one job at a time) and falls back to
  a cold process.
  - Single-flight works through `renderGeneration`, `renderTask` and
    `compilingGeneration`; `daemon.stop()` cancels a job.
  - `finish(outcome)` (~961) publishes the pages, then calls `renderMockup()`.
- **Daemon job settings:** `SessionSettings.canvas + fastSVG + hiddenGraphics +
  extraSettings + \paper { output-filename = … }`, written to
  `<job dir>/pondside-session.ily` and pulled in by a dispatcher through
  `include-settings`. The engraver always adds `TimingDump.listener` to
  `extraSettings`. Per-range Scheme belongs in `extraSettings`.
- **Page files:** `LilyPondEngraver.outputFiles` sorts `base.svg` /
  `base-N.svg`. Pages are read with `EngraveResult.pages()` → `EngravedPage(svg:)`.
- **LilyPond 2.26 hooks** (`share/lilypond/2.26.0/ly/init.ly`,
  `declarations-init.ly`): include-settings files are parsed after
  `declarations-init.ly`, so they can redefine `toplevel-score-handler` and
  `toplevel-text-handler` (both default to `collect-scores-for-book`). Another
  option is to define `default-toplevel-book-handler`, which init.ly prefers
  when it is `defined?`. Through these the job can:
  - drop toplevel markups (front matter, "SDG") for ranges that aren't first
    or last;
  - rebuild the `\layout` score as
    `(ly:make-score (make-simultaneous-music (list music toggles)))`, then
    re-add `ly:score-output-defs` with `ly:score-add-output-def!` and copy the
    header with `ly:score-set-header!`;
  - leave out `\midi`-only scores. The canvas doesn't need MIDI, but check
    `RenderCache` and the playhead first.
- **What `skipTypesetting` breaks** (seen on the probe page):
  - the book title is printed on a mid-score page;
  - the first system shows the long instrument names; set `instrumentName`
    to `shortInstrumentName` at the range start;
  - the page number is wrong: set `first-page-number`;
  - `\midi` scores give "no current dynamic" programming errors (apply the
    toggles to the layout score only).
- **Timing risk:** `TimingDump.listener` is an *engraver* (`Voice \consists`),
  and `skipTypesetting` very likely silences engravers. Range jobs would then
  log timing only for their own range, while `EngraveResult.timing`
  (cue times, playhead) expects the whole piece. Either:
  - keep one job's timing complete: job 0, or the self-check full compile;
  - or merge the ranges' rows. That is only correct if a range's rows are
    exactly its own moments, so verify it.
- **Page map (moment where each page starts):** take it from the last full
  compile. Map each SVG page's first system to its bar or moment, using
  point-and-click links plus `TimingLog` rows (`note`/`skip` rows carry
  file:line:col). `SectionTimeMap` may also help. Store the map in
  `RenderCache` (`Sources/PondsideEngrave/RenderCache.swift`) with the
  pages, keyed by score. Keep `PageRanges.swift` portable (no AppKit;
  `scripts/check-seam.sh`).
- **Pool:** N `LilyPondDaemon`s, N = min(pages, cores − 1, 6). Each warm
  process holds a few hundred MB, so measure memory. One edit cancels all
  jobs. If any range fails, fall back to one full compile.
- **Self-check (as fastSVG does):** when idle after a parallel render, run one
  full compile and compare the pages byte for byte. Merge any boundary whose
  pages differ (e.g. a spanner crossing the break) and remember it in the
  cache. If the page count changes, discard the map.
- **Point-and-click:** range jobs embed the same absolute `textedit://` links,
  so links and diagnostics map back as before. Deduplicate diagnostics
  across jobs, since every job reports parse warnings.

Suggested order:

1. Prototype the range Scheme by hand on the scratch copy:
   `lilypond -dbackend=svg -dinclude-settings=range.ily`. Then compare
   spliced pages with the full compile using `cmp`, as the probe did.
2. `PageRanges.swift` + tests.
3. Range settings in `SessionSettings`.
4. Pool and assembly in `ScoreDocument`.
5. Self-check.
6. Phase 3, if time allows.

Update `docs/DESIGN.md` §5. It currently lists "a per-system tile renderer"
as rejected; explain why page ranges with fixed breaks are different. Also
update `docs/TESTING.md`.

## Validation notes

- `./scripts/check-seam.sh`, then `swift build --build-tests` with
  `~/.swiftly/bin/swift` (6.4.1). Don't use 6.0 on the same `.build`.
- `swift test` needs Xcode, which this machine doesn't have. Verify Engrave
  logic through a scratch probe package, as the user's memory note
  `local-test-limits` says. LilyPond-gated tests skip silently, so say which
  ones ran.
- For the app: `scripts/make-app.sh debug`, then open a scratch copy of the
  test score.

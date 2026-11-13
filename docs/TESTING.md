# Testing

How Pondside is tested today, what each layer can and can't catch, and the
plan for what comes next. Commands are in `AGENTS.md`; this file is about
coverage and intent.

## Layers

| Layer | Runs | Catches | Needs |
|---|---|---|---|
| Seam check (`scripts/check-seam.sh`) | CI, every push | Apple-only imports below `PondsideUI`; `Foundation` in `PondsideCore` | nothing |
| Unit tests (`swift test`) | CI on macOS and Linux | logic in the portable modules | a full Xcode toolchain on macOS (XCTest) |
| Engraving tests | CI against LilyPond 2.24.3 and 2.26.0 | the driver, warm daemon, SVG, timing, Lexicon entries | LilyPond; they `XCTSkip` without it |
| Corpus round-trip / fuzz | CI with `PONDSIDE_CORPUS` | parser losslessness on LilyPond's own regression suite and snippets | the LilyPond sources |
| UI | by hand | layout, focus, HIG behaviour | the running app (`.claude/skills/pondside-ui`) |
| Agent smoke test (planned) | by hand | breaks in Claude Code, opencode or Codex | the agents installed and logged in |

A green `swift test` without LilyPond has tested nothing about engraving:
check the skipped tests before claiming success.

## What the unit tests cover now

`SourceSelectionTests` covers source-agent context for partial single-line
and separate selections, UTF-16 offsets, trailing newlines, invalid ranges,
and the LilyPond skill/contract/tool instructions on first and follow-up turns.
The source selection card is compile-checked with `PondsideUI`; manually
check selecting a word or one line, opening/typing/Escape/submit, scrolling,
file switching, syntax answers and a guarded fix followed by Undo.

- **Core** (`PondsideCoreTests`): lossless CST (`tree.reconstructed ==
  text`), minimal-diff `ScoreEditor` edits and their inverses, note input,
  accidental visibility/entry and contextual glyph toggling (`AccidentalTests`),
  the command catalog and keyboard audit, chronological input-draft edit
  mapping, exact undo/redo source and selection restoration, and constrained
  cue clipboard timing, label collisions, command variants, cross-file paste,
  managed layout anchors and reversible edits (`CueClipboardTests`), and
  content edits without unrelated project audits
  (`UnmeteredInputPlanTests`), pane layouts (including the
  Agent Log toggle), engraving settings, the lens, SuperCollider parsing
  and bracket/quote/comment diagnostics (`SCStructureTests`),
  Score Setup (`ScoreSetupTests`: instrument matching, staff names and
  clefs through variables and files, `front-matter.ily` sections, notes
  and legend, header fields, legend candidates found in the instrumental
  music: `LegendScanTests`).
- **Engrave**: proposed CST/lens construction on every unmetered keystroke
  without disk writes (`UnmeteredInputTransactionTests`), toolchain, daemon, SVG geometry and hit-testing, mockup and
  mix rendering, playback, render cache, shadow history, timing dump; the
  marked section's interpolated edge moments (`SectionTimeMapTests`), the
  staff-line window recipe (`StaffLineWindowTests`) and the bounded raw
  compiler log (`CompilerLogTests`).
- **Timing**: cue timing, handler sync, patch migration (syntax errors take
  precedence and migration leaves malformed sources/dependencies untouched),
  the patch outline and doc (`PatchOutlineTests`: items and their lines, what a handler
  touches, notes kept across rebuilds and flagged stale when their code
  changes, the Lexicon include's load line).
- **Lexicon**: entry loading and validation, engraving each entry, the
  front matter engraving (cover, notes, a legend of real entries) with its
  examples kept out of cue timing (`FrontMatterEngravingTests`), and the
  skills' description of `front-matter.ily`; the SuperCollider Lexicon
  (`SCLexiconTests`: every entry loads with its params in its code, and the
  include of all of them compiles in sclang and builds every SynthDef;
  skipped without SuperCollider).
- **Bridge**: MCP protocol and tools, RPC socket, score context and
  graphics (including the no-graphic `code` layout/index and the hybrid
  empty-section prompt), agent configs (`AgentSetup`), the agent log (`AgentLogTests`:
  JSONL append and incremental read, both agents' event streams, the
  pane's presentation), opencode's models, inline config and log-read
  provider errors (`OpencodeTests`); Codex JSONL, sandbox/MCP configuration,
  explicit conversation resume and reset with a fake CLI (`CodexAgentTests`); the `edit` tool's edits, the patch
  agent's context, `sc_lexicon_add`, the two roles' tools and files, and
  the prompts (`PatchAgentTests`).

`StructuralEditingTests` covers migration, source-only ownership, cross-file
meters, nested tremolos, inherited durations, tuplets, elastic spacers and
full-measure rests, opt-outs, appending measures, contract violations,
ordinary overflow, timed spacer content, shared timing in the lens,
converter-only default choices, grouped layout skips, finite skip repeats,
automatic layout policies, spacing sections, helper upgrades and exclusion
of Scheme/front-matter templates.
Local note-entry tests cover overflow in only the changed measure,
cross-measure continuation (including full-measure rests), preservation of
relative pitches and inherited durations, and unmetered shortening that
retains enough space for other voices. Notation-paste regressions cover
full-bar continuation, several pasted bars, exact fills versus a single
crossing note, meter changes, voice isolation, tuplets, cross-bar slurs/ties,
and byte-exact undo. Inline rejection feedback is rendered offscreen for
visual checks; it must remain click-through and respect Reduce Motion and
Increase Contrast.
`StructuralEditingEngravingTests` checks pitches/durations/moments before
and after migration against LilyPond, the 5/4 → break → 3/2 regression,
full-measure rest resizing, explicit break moments after padding and
opt-out, rejection of hand-edited overflow, and the moments of spacing
sections and page breaks after migrating and resizing independent layout
tracks. These integration tests
skip without LilyPond; a portable model test alone cannot verify the
Scheme helper. `ProjectSourceTransactionTests` covers disk conflicts,
rollback after a later write fails, preservation of intervening external
changes, and exact inverse restoration. Dialog behavior and registration
with the per-file undo manager remain manual UI responsibilities (the app
is compile-checked). `StructuralMigrationTests` exercises actual interpreter
evaluation of custom functions, tagged print/MIDI branches, generated
meters and breaks, generated layout skips and post-events, tremolos,
reused helpers, invalid source, candidate semantic changes, cancellation
and repeat migration, generated front-matter legends, and equivalent
full-measure rest spellings. Source snapshots and inverse edits verify that
planning never writes the user's files.

## Gaps, and unit tests to add

Roughly in order of value.

1. **`AgentSession` against a fake agent.** A small script on `PATH` that
   speaks stream-json (Claude) or ACP (opencode) and replays canned
   transcripts. Tests: a request and its outcome; follow-ups reuse the
   process; restart resumes the session; a resume that fails starts a new
   session; `interrupt` (ACP `session/cancel`; Claude's process ends);
   the "previous request was stopped" note; permission requests answered;
   a process that dies mid-request fails the request and not the next
   process's calls (the race fixed on 2026-10-31); costs as differences of
   the session total. Runs in CI: no model, no network.
2. **`AgentRun`**: `arguments` for each harness (Claude's `--tools`,
   opencode's `--title`), `environment` (tool search off, opencode's
   denied tools, the log variables), `parse` of real captured outputs,
   `commandLine` quoting.
3. **MCP tool-call logging**: with `PONDSIDE_AGENT_RUN` (and the run file)
   set, `tools/call` appends an `mcp` entry with duration and arguments;
   without it, nothing is written.
4. **Prompts**: `graphicsPrompt` and `migrationPrompt` include the skill,
   the context and the speed rules; the follow-up prompt is short.
5. **Score context for real scores**: the selected graphic's definition and
   drawing are found for the scores in `Tests/Scores` (an agent without
   them searches the files and is slow).
6. **Captured transcripts as fixtures**: keep a few real event streams per
   agent version in `Tests/PondsideBridgeTests/Fixtures`, so a format
   change shows up as a diff when they are refreshed.

UI code (`PondsideUI`) stays compile-checked only; keep logic out of it
(the Agent Log's formatting lives in `AgentLogPresenter` for this reason).

## Agent smoke test (planned)

**Why.** Pondside drives two outside programs whose interfaces it doesn't
control. Claude Code's headless interface (`-p`, stream-json, `--resume`,
`--mcp-config`, `--allowedTools`) is the one its Agent SDK uses and is
fairly stable; `--tools` and `ENABLE_TOOL_SEARCH` are newer. opencode's
ACP core (`initialize`, `session/new`, `session/prompt`, `session/update`,
`session/cancel`) is a versioned protocol shared with other editors;
`session/resume` is newer. opencode's own `run --format json` output and
permission names have changed between releases. Unit tests with fake
agents can't see any of that.

**When.** By hand, not in CI: before bumping a version in
`scripts/installer/versions.env`, and when an agent update seems to have
broken requests (the Agent Log, ⌘⌥A, names the version of every session).
CI would need the agents installed and logged in, would spend money on
every push, and model answers vary, so it would fail at random.

**What.** `scripts/agent-smoke.sh`, driving Pondside's own `AgentSession`
and `AgentRun` (a small executable target, or `pondside` subcommand) in a
throwaway folder holding a tiny score, for each installed agent:

1. A request that calls `check` and answers in one word: the MCP server
   connects, a tool call and a reply arrive, the outcome isn't failed.
2. A follow-up that needs the first ("what word did I ask you to
   remember?"): the conversation is kept.
3. Close the session and ask again: the session resumes.
4. Start a longer request and stop it: it comes back stopped, and the next
   request doesn't carry it on (no file written).
5. One `AgentRun` (the migration path) with a one-line prompt.

It prints pass or fail for each step with the agent's version and the
relevant Agent Log lines, and leaves the log in the throwaway folder
(`PONDSIDE_LOG_DIR`). Roughly 30 s per agent, a few cents with Claude,
nothing with opencode's free models.

The end-to-end runs done by hand on 2026-10-31 (Claude Code 2.1.316,
opencode 1.19.4) followed these steps and are the template.

`SourceSelectionTests` covers discontiguous note and cue targets,
Command-click addition/removal (including a note inside a selected passage),
chord members, pitch edits that preserve unselected notes, combined cue
deletion, exact history restoration, unmetered selection preservation, and
explicit selections in the notation lens. Page and lens modifier handling
still require a manual macOS interaction check; the UI target is compile checked.

### Project checkpoint history

`ProjectCheckpointTests` covers authored project text (including SC patches
and custom dependencies), binary/generated/configuration exclusions, deleted
and renamed files, legacy generated files leaving new snapshots while old
revisions remain intact, and serialized concurrent writers. `MCPHistoryTests`
checks both agent roles over MCP: revision lists, saved paths/text, checkpoint
and disk diffs, bad paths/revisions, empty history, and no changes to project
files or the user's Git HEAD/index. Fixtures use temporary project/history
roots; they never use the real Application Support history.

### Coordinated agent score edits

`ScoreEditTransactionTests` covers the MCP `edit_files` path: adding two
shared measures and ordered wrappers across voices, rejecting either half
alone before writing, bad guards, concurrent source revisions, rollback
after a later write failure, role scope, and tool discovery/routing.
These tests use temporary scores and need no LilyPond. They still require
XCTest and a full Xcode toolchain on macOS.

### Notation lens performance

`LensTests` covers selection-only reuse (including separate selections), cache
boundaries and a managed preview whose project deliberately fails contract
validation. `LensModelWorkerTests` covers cancelled requests and changed source
and selection. `SourceSelectionTests` compares indexed overlap lookup with the
exhaustive result at every byte boundary of notes, chords, graces and lyrics.
These regressions require XCTest; the app remains compile-checked, so manually
check rapid arrows across a lens window edge, changing files/selections during
preparation, Escape before an opening completes, and metered/unmetered input.

For repeatable release timings without XCTest, compile the standalone driver
alongside Core (Swift 6.4.1 on macOS):

```sh
swiftc -O -parse-as-library $(rg --files Sources/PondsideCore -g '*.swift') scripts/lens-timing.swift -o .build/lens-timing-run
.build/lens-timing-run
# Optional read-only reference, root followed by included voice:
.build/lens-timing-run /path/to/score.ly /path/to/flute.ly
```

The driver measures nine cold window builds and 10,000 cached selection
updates. Parsing the source CST, MusicXML import/layout and AppKit/SwiftUI
presentation are outside these timings. It also checks indexed selection
against exhaustive lookup. Generated scores contain 100, 1,000 and 4,000
managed measures, with full-measure rests mixed with pitched music. They
intentionally lack the contract runtime: rendering a preview must not depend
on a full project audit.

Local optimized measurements (2026-11-13):

| Input | Cold model median | Cached model selection |
| --- | ---: | ---: |
| 100 managed bars | 0.49 ms | 0.0004 ms |
| 1,000 managed bars | 5.19 ms | 0.0004 ms |
| 4,000 managed bars | 32.85 ms | 0.0004 ms |
| as-the-wind3 flute.ly (53,562 bytes, 1,207 events) | 1.94 ms | 0.0022 ms |

The original 4,000-bar model took about 60 ms at the beginning, middle and end
of the staff. Indexed managed traversal roughly halves that cost, and cold
construction now runs off the main actor. On the real reference, cold model
cost remains around 1–2 ms; the improvement is removing that work from the
presentation path and retaining it across engraving updates. These are model
timings, not an end-to-end frame-latency guarantee.

The next profiling targets, if visible latency remains, are source mutation
and AppKit presentation: metered `apply` still parses its proposed source and
performs local content-length verification before requesting the lens; TextKit,
source highlighting and engraving-map refresh also share the main actor.
A cold window still needs a staff-wide context/timeline on its worker. A
per-CST prepared timeline cache would reduce repeated cold navigation across
window boundaries; direct renderer-model generation could remove MusicXML
import. Neither is needed for selection-only reuse, and both need broader
semantic checks before replacing the existing adapter.

# Code health review, December 2026

A full read of the codebase for naming, duplication, placement, complexity,
Zig best practice, tests and docs, followed by a cleanup that applied the
accepted findings. It was unplanned work, so it has no roadmap entry. This
file is its record.

- **Scope:** every file in `src/`, `bench/`, `testcore/` and `build.zig` (116
  files) as of `d540ceb`. `spikes/` and `vendor/` were out of scope.
- **Findings:** 184. 167 were accepted and applied, 3 were rejected and 14
  were kept as skips (see [Not done](#not-done)). Two bugs were found: one was
  fixed and one is deferred.
- **Result:** 14 PRs (#16–#29), squash-merged to `main` from `0b569f4` to
  `561965e`. 130 files changed, +6,963 / −6,887 lines.

Finding IDs (`C-n` for cross-module, `CC-n` for consolidation candidates,
`Gg-n` for module groups, `B-n` for bugs) appear in the commit messages. On a
squashed commit, look for them in its PR's description and in the original
commit list. The audit notes themselves were kept out of the repo.

## Changes made

| PR | Commit on `main` | What |
|----|------------------|------|
| #16 | `0b569f4` | **Test safety net.** A `check-tests` build step (`scripts/check_tests.zig`) fails `test` and `bench-test` when a file with a `test` block isn't imported by `src/main.zig` or `bench/main.zig`. Its first run found `controls/file.zig`, whose tests had never run. CI now runs `zig build bench-test`. The `termbench` build step was removed (the spike stays in `spikes/`). |
| #17 | `1428dc1` | **Moves and renames**, with no content edits. A new `src/fs/` (`path`, `dirs`, `atomic`, `cwd`), a new `src/ui/` (`boxes`, `statusline`, `leader`), and `src/testing/` (`HttpServer`, `zip_writer`, `TestScreen`, `pty`). Also `term/kitty_objects.zig` (which ends the `term/` ↔ `render/` cycle), `term/text.zig`, `cores/Fetcher.zig`, `play/stats_line.zig`, and `app.zig` → `browse.zig`. |
| #18 | `9161a61` | **UI kit.** The shared parts of the three panel screens (browser, controls, save explorer) moved to `ui/`. `common` holds modes and quit prompts, `keytable` holds key labels and `KeyTable(Action)`, `panel` holds geometry, `Frame` and `drawPrompt`. Also `effects.zig` (`Effects(T, n)`) and `ListCursor.zig`. The leader-key conflict check moved to `config/conflicts.zig`. |
| #19 | `87da859` | **Shared helpers.** `src/time.zig` (`earliest`, `utcParts`, `Clock`, `FakeClock`), `session.writeFd`/`setNonblock`, and `fs/atomic.writeAtomic`/`writeAtomicIn` with `keep_bak`. Also `catalog.placeRom`, `text.joinList`, `text.utf8Cut` and `Message(n)`, `log.report`, `resolve.cannotOpenCores`, and one `fs/reason.zig` table of error wording. |
| #20 | `7f73dc2` | **Config.** `Config.Input` became `keyname.Reserved` and is embedded where it was copied. `cli.Tuning` holds the values derived from config. One `play.gameConfig`, one reserved-key reason table, `controls.lua` named once, and `saves.dir` normalized. Lua's version is logged at startup. |
| #21 | `6ef4245` | **CLI and main.** One `commandFailed`, one `confirmer` and one flush-and-return in `main`. `fs/dirs.userDir` builds all five user directories. `state.zig` gets one `pathProblem` for both the save and load checks. One comptime option table, and a test that checks the help's game keys against the defaults. |
| #22 | `7e1d081` | **Play loop, part 1.** `Engine.runOne`/`finish`, and `tick` returns the frames it ran. The engine's dead `quit` command is gone. `Modes`' key handling was flattened, `Outcome.merge` uses `inline for`, and `nerdFontTerminal` moved into `Terminal.zig`. There is one `statusline.Volume`. |
| #23 | `562d345` | **Play loop, part 2.** `play/Session.zig` is the game session that `temui play` and the browser both drive (they had two copies). `play/GameSaves.zig` took the saving code out of `Game.zig` (1,600 → 1,355 lines). `Game.showPanel` sets the diagnostic for all three panel hosts. |
| #24 | `a62f8da` | **Module cleanups A** (term, render, audio, libretro, testcore, build, bench). Dead code was deleted (`session.Input`, `Device.stop`/`check`, `support_no_game`), along with C shims nothing called. There is one async-signal-safe `uncontain()`. `std.meta.eql` replaces hand-written comparisons, `host.openCore` is shared by `load` and `probe`, and `build.zig` has one `cachedLib`. Also the fix for bug B-1, and doc fixes. |
| #25 | `55a4451` | **Module cleanups B** (cores, saves, browse, root). `Context.Source` makes the browser's installer and `temui core install` choose the URL and keys by one rule. `Writer.Tag` is typed, `Sram` borrows the `Rom`, and `Reader` is slimmer. `ppm.header` is shared, and doc fixes. |
| #26 | `eb9d014` | **Shared test fixtures.** `testcore/spec.zig` declares the test core's sizes, keys and SRAM layout, which replaces about 20 literal copies. Shared helpers: `testing/ServedCore`, `logs`, `tmp`, `strings` and `audio/test_tone.zig`. Timing tests were changed to assert how something ended rather than how long it took (D14). |
| #27 | `a305fbd` | **Test helpers by module.** `load.TestDir`, `schema.checkForTest`, `TestScreen.span`/`expectSolid`, `pty.Run.expectExit`/`expectCount`, `Listing.TestTree` and `Store.openIn`. A pure `pollTimeoutMs` with its own test. |
| #28 | `2fc2c24` | **`pub` surface.** `pub` was dropped from every declaration used only by its own file, one commit per module. |
| #29 | `561965e` | **Deprecated std names** (Zig 0.17). `bufPrint`, `allocPrint`, `indexOf*`, `std.fs.path`, `max_path_bytes`, `StaticBitSet` and `OptimizeMode` were replaced by their new names, one commit per family. |

## Behavior changes

Each was its own commit, with the tests and docs it affected changed in the
same commit.

| Finding | PR | Change | Tradeoff |
|---------|----|--------|----------|
| C-13, G7-9 | #19 | `writeAtomic` returns the underlying error (`NoSpaceLeft`, `AccessDenied`, …) instead of `WriteFailed`. | None in practice. One caller, `cores/commands.zig`, had read `WriteFailed` as "the output writer failed", so a failed pin write was dropped with no `temui: <core>:` line. It is now reported, and the browser's install box shows the cause. |
| C-11 | #19 | Long messages are cut at a code-point boundary. | Before, a cut in the middle of a code point showed `\xNN` escapes; now the message ends one code point earlier. Only very long non-ASCII messages are affected. |
| C-12, G5-8 | #19 | `saves import` failures are logged at warn. | Affects the log file only. |
| G11-3 | #19 | "Can't open the cores directory" is logged at err everywhere, as the same sentence that is printed. | Before, `app` logged it at warn and `main` at err. The browser's installer had a fourth copy, which now matches too. |
| C-21 | #19 | Every error other than `FileNotFound` goes through one `fs/reason.zig` table. | Each caller keeps its own `FileNotFound` sentence. Errors that used to print a raw `@errorName` (in the browser, `saves import`, config loading, `config path` and Lua modules) now get words. The `NotDir` wordings were merged into one, "not a directory". |
| G6-4 | #20 | `saves.dir` is stored `fs/path.normalize`d and checked with `fs/path.isAbsolute`. | On Windows, `"\saves"` (rooted, no drive) is now refused, and `"C:saves"` is accepted as `C:\saves`. On POSIX, `"/a/dir/"` becomes `"/a/dir"` and `"/a/../b"` becomes `"/b"` (lexical, as the browser stores paths). |
| G6-9 | #20 | The startup debug line logs Lua's version beside miniaudio's. | Affects the log file only. |
| G11-6 | #21 | With `HOME=""` (or `USERPROFILE=""`), `~` in the path prompt means "no home directory" instead of the empty string. | Matches `config.lua` and `--state`. |
| G11-14 | #21 | `temui run` without `--headless` says to use `temui play`, and `usage` marks `--headless` "(required)". | Before, it said interactive run "arrives in a later item". |
| G11-21 | #21 | The browser's log line and error box for a bad `cores.base_url` show the redacted value. | Matches `main`'s message. |
| G5-4 | #25 | The fetcher no longer logs its own diagnostic at warn; the caller logs it once. | The log loses one duplicate line per failed download. |
| G5-5 | #25 | `Check.lib_hash` is gone and the install record is read before the library is hashed. | A broken record whose library also can't be read now lists as `broken record`, not `unreadable (<error>)`. The record is what needs repair either way. |
| G11-25 | #25 | `temui detect` prints "ascii color:". | The JSON field already said `color`, so scripts reading the JSON are unaffected. |

By-products, noted in their commits rather than made separate behavior
changes:

- G11-16 (#25): a failed write of `temui run`'s summary line now fails the
  command (exit 1). Before, it was dropped silently.
- G8-13 (#23): a save notice over 160 bytes is cut at a character boundary,
  and the status line now refreshes after a failed state load as well as
  after a successful one.
- C-13 (#19): the log line for a failed `.bak` restore moved from the `saves`
  scope to `atomic_file`.
- G11-8 (#21): the state-load warning names the problem with the same
  wording as the save check ("it isn't absolute").

## Bugs

- **B-1, fixed** (#24). `bench/live.zig`'s reader thread `continue`d after a
  failed `read`. With stdin closed or revoked, it spun at 100 % CPU until the
  run's deadline, and the spin was counted in the CPU time the bench reports.
  The reader now records `read_errno` and stops, so the run ends as failed
  with a reason. Regression test: the reader on a directory fd, where every
  read fails with `EISDIR`, stops before a deadline. Linux CI then showed that
  glibc refuses the reader's 256 KiB thread stack (static TLS), so the reader
  now uses the default stack.
- **B-2, deferred.** `src/testing/pty.zig:149`: the pty harness's `log_mark`
  starts at 0, so a script's first `.log` wait also matches lines that earlier
  runs of the same test appended to the shared log file. In
  `browse/smoke_test.zig`, "roms.open_last … a missing one opens its
  directory" can then send its key before its own read finishes, and fail.
  This is the cause of 1 failure in 20 runs of `scripts/stress-tests.sh`. The
  bug predates the cleanup. **Fix:** before the fork, set `log_mark` to the
  log file's current length (0 when it is missing).

## Not done

### Known gap

- **G7-16:** `saves import` places a ROM's system by extension only. A ROM
  with an unknown extension that is played with `--core snes9x` saves under
  `saves/snes/`, but `saves import` refuses it as "unknown system". The fix is
  a `--core` option for `saves import`, which is a feature, so it was left for
  a later cycle.

### Rejected

- **G3-2:** a generic `CellGrid(Cell)` for the ASCII and half-block backends
  (about 80 lines saved). A comptime generic in the render hot path reads
  worse than two straight copies, and the goldens keep the two in step.
- **G4-18:** making `host.Frame` an alias of `render/layout.Frame`.
  `libretro/` would then depend on `render/` just to save a three-line bridge.
- **G9-7:** measuring the status line with `displayWidth` (a combining mark
  counts as 0 cells). On some terminals the line would overrun by one cell per
  combining mark, so `cpWidth` stays as the conservative rule. NFD names are
  still measured one cell wider per mark than they draw.

### Skipped (no change)

- **G2-10:** `switchToLegacy` and `switchToKitty` share a body. The named
  forms read better at their single call sites.
- **G2-11:** `caps.no_overlay_z` is an empty list. It is the documented place
  to add a terminal that ignores the z-index, and costs nothing.
- **G3-9:** a `clear(w)` on each cell backend. It would only have come with
  G3-2, which was rejected.
- **G3-10:** `halfblock.zig` would be `HalfBlock.zig` by the naming rule. The
  three backend files keep one parallel form.
- **G4-6:** `Output.open`'s field-by-field copy. A whole-struct assignment
  would race with the backend's event thread. A comment already says so.
- **G5-17:** the zip writer's two headers repeat nine fields. The code is
  test-only and mirrors the format spec.
- **G7-13:** `saves/Writer`'s private `elapsed`. Its clock duplication was
  covered by C-10 (`src/time.zig`).
- **G7-14:** `layout.System` mirrors `catalog.System` through an exhaustive
  switch. A new catalog system then fails to compile until it is placed,
  which is the point.
- **G7-15:** `Sram.queueWrite` copies SRAM twice per write. Sharing one buffer
  across threads would need reference counting. SRAM is at most 128 KiB and
  is written seconds apart.
- **G7-17:** the explorer view's frame code. Superseded by C-7 (`ui.panel.Frame`).
- **G9-18:** `width`, `writeClean` and `writeCleanFit` in `term/text.zig`.
  Each is eight lines with its own stop rule, and one loop with flags would
  read worse.
- **G10-11:** the browser groups its read-starting actions in one switch arm.
  The grouping keeps the "one read at a time" rule in one visible place.
- **G10-13:** `romStem` and `Listing.Entry.stem` share one expression, and
  `romStem` first takes the last path component.

### Dropped or reshaped while applying

Before changing code, each cleanup step re-checked its findings against
`main`. Most held as written. Changes worth knowing:

- **`utf8Decode` was left alone** (C-22, #29). Zig 0.17.1 deprecates it
  without a replacement, and std's own `Utf8Iterator.nextCodepoint` still
  calls it. All five call sites pass exactly the slice whose length the first
  byte gives, which is the safe use. Revisit when std removes it.
- **`std.builtin.OptimizeMode`** became `std.lang.Optimize` (C-22), because
  `std.builtin` itself is deprecated.
- **C-1's check** is a small host tool run as an always-run build step,
  because Zig 0.17's build steps can't run custom code at make time.
- **CC-10:** `term/text.zig` keeps its own `dim_on`/`dim_off`. Taking them from
  `render/sgr.zig` would make `term/` import `render/` again.
- **G11-2:** "compute `forRom` once" was dropped. The two calls were on two
  different types, each already computed once.
- **C-19:** `Game.showPanel` was added, because the check showed it still has
  three callers after G11-1.
- **G6-6, G5-13 and half of G10-6** had already been done by earlier PRs.
- **Already gone by #28 (`pub` surface):** `Sram.dir`, `Sram.name`, `Game.saveState` and
  `statusline.strike_on`/`strike_off` were already gone or had moved by then.
  `Pacer.max_lag_ns` stays `pub` (`Engine` logs it).

### Left as is, for a later pass

- The log scopes `.atomic_file` (`fs/atomic.zig`) and `.app` (`browse.zig`,
  `fs/cwd.zig`) kept their names after the moves. Renaming them changes log
  lines, and the browser smoke test matches `info(app): `.
- `fs/path.zig`'s `//!` still opens with "Logical paths for the browser",
  though the module is now shared.
- `spikes/termbench` is not built since #16. It was kept as a record and
  excluded from the std renames, then deleted; `00d05cf` is the last commit
  that has it.

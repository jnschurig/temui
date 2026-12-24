# Comment removal, December 2026

Every comment was removed from temui's own code, and `zig build lint` now
refuses new ones. Where a comment told a reader something needed to avoid a
mistake, the code was changed to say it. It was unplanned work, so it has no
roadmap entry. This file is its record.

- **Scope:** all tracked files except `vendor/` and markdown, as of `00d05cf`,
  the last commit with the comments. `git show 00d05cf:<path>` shows them.
- **Result:** 7,976 whole-line comments in the Zig files before, 3 after. Those
  3 are only a URL, which the rule allows.
- **Pull request:** #34, two commits per area: the code changes with their
  tests, then the comment deletions.

## What was removed

Each comment block in the Zig files got an entry per kind of information it
carried, 5,187 in all.

| Kind | Entries |
|---|---|
| Says what a block or function does | 3,110 |
| Restates the code | 579 |
| Backed by a test | 280 |
| Unit, range or valid values | 275 |
| Thread or ordering rule | 188 |
| Ownership or lifetime | 187 |
| Overview of a file | 143 |
| Error contract | 129 |
| Protocol or file format | 121 |
| Works around an issue elsewhere | 93 |
| Reason for a choice | 82 |

| Decision | Entries |
|---|---|
| Deleted | 4,989 |
| Replaced by a code change | 65 |
| Deleted, information lost | 133 |

"Backed by a test" was decided by reading the test, not always by breaking the
code to see it fail. "Lost" lists what was flagged as worth knowing; it is not
exhaustive.

## What replaced them

- **Types that prevent the mistake:** `Pinned` asserts that a struct hasn't
  moved. The save writer's queue and the watchdog's input are reachable only
  through their lock. A core library can be probed only after its signature is
  checked. The audio ring has a `Producer` and a `Consumer`.
- **Compile-time checks:** the core's entry points against `libretro.h`, the
  size of the terminal cleanup, menu labels, and the order of keys in a table.
- **Isolated workarounds:** `src/libretro/zig_unwinder_0_17_1.zig` stops
  compiling on any other Zig version.
- **Tests** for rules that would crash, hang or lose saves if broken: 1,146
  tests before, 1,189 after, not counting the lint package's.

## What was lost

Mostly facts about other systems and orderings that no test covers. Before
changing code in these areas, read the old comments:

| Area | Examples of what no longer has a note |
|---|---|
| `src/control` | Windows socket and handle quirks, memory ordering between frame writer and reader, the order in which entries, sockets and claims are removed |
| `src/play` | the order of start and teardown, slices that point into the viewer or the explorer, why the watchdog avoids `ExitProcess` |
| `src/term` | macOS can't poll `/dev/tty`, signal and pipe ordering around restore, probe ids |
| `src/cores`, `src/libretro` | the order of rename and pin, how each OS searches for libraries, which core calls are allowed before `retro_init` |
| `src/fs`, `src/saves` | Windows can't rename or delete an open file, inode numbers repeat across filesystems |
| `src/config/lua_shim.c` | a Lua error is a `longjmp` and must never cross a Zig frame |

## Bugs found

| Bug | Status |
|---|---|
| A frame of full-range noise overflowed the zlib buffer and ended the game | Fixed |
| A config could hang temui: finalizers, slow patterns, blocking calls, an endless `xpcall` handler. It is now reported as stuck after 10 s and temui exits | Fixed |
| `-Dcpu` features leaked into the baseline cross build | Fixed |
| `config init` can't put the old file back if writing the new one fails partway, for example on a full disk. The message names the `.bak`, so nothing is lost | Open |
| The test `claims at once from many threads` failed once with `RegistryBusy` on an overloaded machine | Open |

Five problems in tests and test scripts were fixed too, among them a test for
precompiled configs that passed without the protection.

## Checked against `00d05cf`

- **Behavior:** frame dumps in each pixel format, `ctl` replies, command-line
  output and `play`'s screens are the same.
- **Speed:** no regression in the encode, wake and control benches, run in turns
  with the old build on an M-series Mac. Median control throughput is within
  0.5 %.

## Linters

`zig build lint` runs the comment check (`lint/src/`), zlinter, shellcheck,
shfmt, actionlint and clang-tidy. The pre-commit hook and CI run the same step.
zlinter's `no_swallow_error` stays off: the ignored errors that were sampled
are deliberate, and the ban leaves no way to mark one exception.

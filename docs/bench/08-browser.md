# Item 08 — ROM browser verification

Roadmap item [08](../roadmap/08-tui-shell-and-rom-browser.md). Decisions: [D4](../decisions.md#d4-core-acquisition--nightly-buildbot-pinned-on-first-download), [D11](../decisions.md#d11-persistence-and-config--sram-autosave-save-state-slots-a-lua-config-a-json-state-file), [D15](../decisions.md#d15-interaction-model--modal-game-mode--tui-mode). Raw data: [`08-data/`](08-data/).

## Summary

- **Browsing works in Rex on a real ROM tree** (`roms/{gb,snes,xbox360}`, 16 SNES ROMs). Directories come first, each ROM shows its system, and the two `Zelda no Densetsu…` ROMs (`.sfc` and `.smc`) show their extensions. `l`, `h` (with the directory just left selected), `/` filtering, `:` with Tab completion (`~/ga` → `~/games/` → `~/games/roms/`), help, `R`, the menu, Ctrl-C and quitting all behave as specified. The next run starts in the saved directory.
- **Launching, returning and switching:** snes9x 1.63 (Super Mario All-Stars + Super Mario World) launched from the browser. `e` paused it and showed the browser with the ROM selected, and `i` resumed it. Enter on a Game Boy ROM asked first, then stopped snes9x and loaded gambatte (Metroid II). Switching back **reloaded snes9x in the same process** with no problem: neither core needed a workaround ([`rex-launches.jpg`](08-data/rex-launches.jpg)). A game paused before `e` stayed paused after `i`.
- **Reset:** Space `r` asked with the game's name, and Enter reset gambatte (`play: reset` in the log).
- **Install on launch** (`--core sameboy`, not installed): the box named the core and added the macOS unsigned note. Esc during the download cancelled it (`…sameboy_libretro.dylib.zip: canceled`) and left nothing in the cores directory. A second try downloaded, probed and pinned SameBoy 1.0.5 and launched it, logged as `(installed just now)`.
- **A stuck mount** (a WebDAV mount of a local server frozen with `SIGSTOP`; a `readdir` on it blocks in the kernel until webdavfs gives up after about 90 s): the saved directory on it fell back to the working directory after exactly 3 s, with a notice naming it. A path typed at `:` showed "Reading…", Esc cancelled the read and kept the prompt, and with two reads stuck a third said the reader was busy. Quitting exited in 0.18 s (`a directory read is still running; exiting without waiting for it`), with the terminal back in cooked mode with echo.
- **Half-block** (`--renderer halfblock`) and **game input disabled** (Rex through GNU screen, which doesn't answer the kitty keyboard query) both browse, launch, return and resume. With input disabled a launch lands in TUI mode with `GAME MODE DISABLED`, and the mode key shows the protocol notice.
- **Two bugs found and fixed during the run:**
  - Enter in the `:` prompt stat'ed the path on the main loop, so a path on a stuck mount froze temui until two Ctrl-Cs (the watchdog quit it as designed: exit, `temui: not responding; quit`, terminal restored). Enter now reads the path through the reader thread like Tab does: a directory becomes current, `NotDir` means a file (launched if its extension is a ROM's), and the reading notice and Esc apply.
  - Retrying an install right after cancelling one could say "a cancelled install is still ending" for up to 100 ms after it had ended (the job wasn't reaped until the next poll). `Installer.start` now reaps a job that has ended.
- **Game mode stands out** (added in the cycle): in `temui play`, Esc toggled game mode → TUI → game, running and then paused. TUI mode drew the picture at about 40 % brightness, game mode at full, and each switch redrew the paused frame ([`rex-dim.jpg`](08-data/rex-dim.jpg): game, TUI, game, TUI paused, game paused).
- **The browser over a game** (added in the cycle): `e` opened the browser as a bordered panel over the paused game, dimmed around it. With kitty graphics the game showed darker still behind the list. With half-block the panel was plain. Esc closed the menu, then cleared the filter, then returned to the game in TUI mode (still dimmed), and a further Esc gave the game the keys ([`rex-panel.jpg`](08-data/rex-panel.jpg): top row kitty, bottom half-block; TUI, panel, menu, back with Esc, game mode).
- **Ghostty:** checked by hand by the project owner, including the dimmed TUI mode, the panel over the game and the Esc toggle: everything worked as expected. No per-check results were recorded.

## Method

| | |
|---|---|
| Machine | Apple M2 Max, macOS 26.7.3 |
| Terminals | Rex (server 0.1.0-preview.19; kitty graphics and kitty keyboard flags 15); Rex through GNU screen 4.00.03 for the disabled path |
| Build | `zig build -Doptimize=ReleaseSafe`, branch `tui-shell-and-rom-browser` |
| Cores | snes9x 1.63 204ea1c, gambatte v0.5.0-netlink b14881d (both installed and pinned, unsigned, by 07); SameBoy 1.0.5 90e2899 (installed by this run) |
| Date | 2026-12-04 |

Runs were driven by [`08-data/rex-drive.sh`](08-data/rex-drive.sh). It starts bare `temui --verbose` in a pane split beside the caller's, in the ROM tree, and sends keys with `rex send-key`. After each action it saves the pane's text (`rex capture`) and a screenshot of the window. Each scenario's captures are in `08-data/rex-<scenario>-screens.txt`, and its info-level log lines in `08-data/rex-<scenario>.log` (home and scratch paths redacted; per-key input, core stdio and libretro environment lines dropped).

**The stuck mount:** a local WebDAV server (`uvx wsgidav` on 127.0.0.1:8088) mounted with `mount_webdav`, which needs no root, then frozen with `kill -STOP`. A directory not yet listed through the mount then blocks any `opendir` on it. `browser-state.json` pointed at one such directory, and `STUCK` named another.

**Reproduce:** `zig build -Doptimize=ReleaseSafe`. In Rex, run `docs/bench/08-data/rex-drive.sh OUTDIR WINDOW SCENARIO ROMS [temui args]`, where `WINDOW` is the Rex window's CGWindowID and `ROMS` holds `snes/` (with a "mario" ROM) and `gb/`. The scenarios are `play`, `browse`, `install` (add `--core <a core not installed>`), `quick` (add `--renderer halfblock`, or set `WRAP="screen -q"` for disabled input) and `stuck` (set `STUCK`, and point the state file at the mount first).

## Results

### Rex

| Check | Result | Capture |
|---|---|---|
| Starts in the working directory with no state file; logs why | ✓ | play 01 |
| Dirs first; ROM rows with system; `.sfc`/`.smc` twins show extensions | ✓ | play 02, browse 01 |
| `/` filters as typed; Enter keeps the query in the header | ✓ | play 03–04 |
| Enter launches; `browser-state.json` gets the ROM's directory | ✓ | play 05, log |
| `e` pauses and shows the browser, ROM selected, game in the status line | ✓ | play 06 |
| `i` returns to the game (in TUI mode, where `e` was pressed), running again | ✓ | play 07 |
| `h` selects the directory left | ✓ | play 08 |
| Switch prompt names both games; Enter stops snes9x, loads gambatte | ✓ | play 09–10 |
| Menu lists `e` ROM browser and `r` reset; Space `r` prompt; Enter resets | ✓ | play 11–13 |
| Switch back: snes9x reloaded in the same process | ✓ | play 14–15, [`rex-launches.jpg`](08-data/rex-launches.jpg) |
| Paused before `e` → still paused after `i`; `p` resumes | ✓ | play 16–17 |
| Next run starts in the saved directory | ✓ | browse 01 |
| `:` Tab completes `~/ga` → `~/games/` → `~/games/roms/`; Enter goes there | ✓ | browse 02–04 |
| `:` on a missing path: message, prompt kept | ✓ | browse 05 |
| `?` help from the tables; `?` typed in search | ✓ | browse 06–09 |
| Ctrl-C transient; Space menu; `q` Enter quits | ✓ | browse 10–11 |
| Install box with the macOS note; progress box; Esc cancels, nothing installed | ✓ | install 01–03 |
| Install, probe, pin, launch (`installed just now`) | ✓ | install 04, log |
| Saved dir stuck: "Reading…", then the working dir at 3 s with a notice | ✓ | stuck 01–02 |
| `:` on a stuck path: "Reading…", Esc cancels the read, prompt kept | ✓ (after the fix) | stuck 03–04 |
| Two reads stuck: the reader is busy | ✓ | stuck 05 |
| Quit with reads stuck: exits at once, terminal restored | ✓ (0.18 s) | stuck log |
| `--renderer halfblock`: launch, `e`, `i` | ✓ | halfblock 01–04 |
| Game input disabled: browser works; launch lands in TUI with the flag | ✓ | disabled 01–04 |

### Ghostty

Checked by hand by the project owner on 2026-12-04, with real key holds: browsing and launching, `e` and Esc back, the dimmed TUI mode and the panel over the game. Everything worked as expected. No per-check table was kept.

## Notes

- **`i` from the browser returns to TUI mode**, the mode `e` was pressed in, with the game dimmed; Esc (or `i` again) then gives it the keys.
- **Launching a ROM still reads it on the main loop** (`host.load`), as `play` does. A ROM on a stuck mount would freeze temui until the watchdog's two Ctrl-Cs. Only directories are read on a thread (requirements §2).
- The SameBoy zip is 111 KB, so the progress box showed `0 KiB` and then the game: the counters are covered by the Installer tests with a stalled loopback download.

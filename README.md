# temui

A single-binary, dependency-free, terminal-based [libretro](https://www.libretro.com/) frontend, written in Zig.

- Play SNES, NES and Game Boy games in your terminal, using kitty graphics where the terminal supports it and half-block or ASCII rendering everywhere else.
- Run headless instances that can be attached, detached, sped up, slowed down, and scripted by bots and agents over a local control socket.

The name combines **TUI** (terminal user interface) and **emu** (emulator).

## About

This section describes the design; see [Status](#status) for what works today.

temui is an emulator frontend: it doesn't emulate consoles itself. It loads [libretro cores](https://docs.libretro.com/guides/core-list/) (the emulators that RetroArch also uses) at runtime and drives them through the libretro C API. On first use it downloads the core it needs from the libretro buildbot, then keeps that version until you update it explicitly.

Everything else happens in the terminal:

- **Video:** each frame is drawn with the best method the terminal supports: kitty graphics, Unicode half-blocks, or ASCII. The method is chosen automatically and can be overridden.
- **Input:** the keyboard (via the kitty keyboard protocol where available, or the Windows console) and gamepads.
- **Audio:** audio plays through the system's sound output, with no extra libraries to install.
- **Modes:** in game mode, every key goes to the game. A mode key switches to TUI mode, which uses vim-style keys and a Space-leader menu. Running `temui` with no arguments opens a searchable ROM browser.
- **Instances:** each game runs as its own process, either in your terminal or headless in the background, and you can attach to it later. There is no daemon. Scripts and AI agents can drive any instance through a versioned JSON protocol over a local socket.

It ships as one binary for Linux, macOS and Windows on x86_64 and aarch64, with nothing else to install.

## Status

Pre-alpha: temui can download and pin a core (see [Cores](#cores)), browse your ROMs and launch them (see [Browsing ROMs](#browsing-roms)), and play a game in the terminal with the keyboard and sound (see [Playing a game](#playing-a-game)). It keeps game saves and save states, and resumes a game where you quit it (see [Saves and states](#saves-and-states)). It also remembers the audio level, the last ROM, the last launch directory and the controls you remap (see [Controls](#controls)). Settings live in a Lua config file (see [Configuration](#configuration)). The browser offers to install a missing core; `play` doesn't. It can also run a core headless and dump frames to image files (see [Running a core headless](#running-a-core-headless)).

- [Architecture decisions](docs/decisions.md): what was chosen and why (D1–D15).
- [Roadmap](docs/roadmap.md): ordered work items, each with a seed prompt in [`docs/roadmap/`](docs/roadmap/).

## Building

The Zig version is pinned in [`mise.toml`](mise.toml); install it with [mise](https://mise.jdx.dev/).

```sh
mise install                              # install the pinned Zig and linters
zig build                                 # native binary: zig-out/bin/temui
zig build test                            # unit tests, several processes at once (-Dtest-shards=N)
zig build cross -Doptimize=ReleaseSafe    # all six targets: zig-out/<os>-<arch>/ (macOS host)
zig build cross-linux cross-windows -Doptimize=ReleaseSafe   # the four that build on any host
zig build lint                            # every linter; comments are banned, except a lone URL
zig build bench                           # benchmarks: zig-out/bin/temui-bench
zig build bench-control                   # what the control server costs (about two minutes)
zig build bench-memory                    # what reads by bus address cost (seconds)
zig build bench-delay                     # key press to drawn frame (about a minute and a half)
```

The two macOS targets need the macOS SDK (for Core Audio's headers, used by miniaudio), so they build only on a Mac; `cross-macos` builds just those. Linux and Windows build from any host.

`temui-bench encode` times each renderer backend without a terminal; `temui-bench live` draws in the current terminal at a paced 60 fps and reports frame rate, frame-interval p99 and CPU; `temui-bench control` measures what the control server costs a headless run ([results](docs/bench/12-control.md)); `temui-bench memory` times reads by bus address ([results](docs/bench/29-memory.md)). `temui-bench --help` lists the options.

## Cores

temui downloads [libretro cores](https://docs.libretro.com/guides/core-list/) from the libretro buildbot's nightly channel and **pins** each one by SHA-256: it keeps the version you installed until you run `temui core update`.

```sh
temui core install snes gb            # systems or core names: snes9x, fceumm, nestopia, gambatte, sameboy, ...
temui core list                       # installed cores, rechecking each hash
temui core update                     # every installed core (or name some)
temui core update --check             # change nothing; exit 10 if an update is available
temui core remove gambatte
```

| System | Default core | Alternative |
| --- | --- | --- |
| `snes` | snes9x | — |
| `nes` | fceumm | nestopia |
| `gb`, `gbc` | gambatte | sameboy (not on linux-aarch64) |

Installing a core that is already installed does nothing and makes no network request. `install` prints the core, its version and build date, whether it was signed, and the start of its SHA-256. `list` shows each core's status: `ok`, `modified` (the library no longer matches its pin), `missing` (a record without a library) or `broken record`. `update` is the only command that changes an installed core, and it also repairs a `modified`, `missing` or broken one. It refuses a signed build older than the one pinned unless you pass `--allow-downgrade`. With several names, each is handled in turn and the exit status is 1 if any failed.

**Signatures.** On linux-x86_64, linux-aarch64 and windows-x86_64 the buildbot signs every core, and temui checks the signature against libretro's public keys before installing. A signature that is present but doesn't verify always stops the install. If the buildbot publishes no signature for a core, `install` and `update` refuse it unless you pass `--allow-unsigned`, which records it as `unsigned`.

**macOS cores are not signed by libretro.** temui trusts the first download (protected only by HTTPS) and pins it by hash, so later changes are detected. Install says so each time.

**windows-aarch64:** the buildbot publishes no cores for it, and an x64 DLL can't load into an ARM64 process. `core install` and `core update` fail with a message; supply an ARM64 core yourself and pass `--core <path>`.

Cores live in the per-user data directory (`temui --help` shows it), beside one `<core>.json` pin record each:

| OS | Directory |
| --- | --- |
| Linux | `$XDG_DATA_HOME/temui/cores` (default `~/.local/share/temui/cores`) |
| macOS | `~/Library/Application Support/temui/cores` |
| Windows | `%LOCALAPPDATA%\temui\cores` |

**Network.** HTTPS uses the system's certificate store, with no fallback to unverified TLS. `https_proxy`, `HTTPS_PROXY` and `all_proxy` are honored; `NO_PROXY` is not. The config key `cores.buildbot_url` replaces the base URL (default `https://buildbot.libretro.com/nightly`) for a mirror, and `TEMUI_BUILDBOT_URL` overrides it; it must be `https://`, and signatures are still checked. Connecting times out after 15 s, and a download stalled for 30 s fails. When stderr is a terminal, a progress line shows while downloading.

## Browsing ROMs

Run `temui` with no arguments in a terminal to open the ROM browser. It shows one directory at a time, its subdirectories and then its ROM files (`.sfc`/`.smc`, `.nes`, `.gb`, `.gbc`, each shown with its system), and starts in the directory you last launched a ROM from, else `roms.dir` from the [config](#configuration), else the working directory. With `roms.open_last = true` it launches the last ROM you played straight into game mode instead (a ROM or core that's gone opens its directory, with a notice saying why).

```sh
temui                                     # browse, starting in the last launch directory
temui --core ./snes9x_libretro.dylib      # use this core for every launch
temui --renderer halfblock --mode-key ctrl-g
```

It takes `--core`, `--renderer`, `--keyboard`, `--mode-key`, `--overlay` and `--no-audio` as `play` does. Options for one ROM (`--speed`, `--paused`, `--duration`, …) belong to `play`.

| Key | |
| --- | --- |
| `j` `k`, ↓ ↑ | Down, up |
| `g` `G`, Home End | First, last entry |
| PgDn PgUp, Ctrl-D Ctrl-U | A page down, up |
| `l`, → | Into the directory |
| `h`, ← | The parent directory, with the one you left selected |
| Enter | Into the directory, or launch the ROM |
| `/` | Search: type to filter (Space separates terms); Enter keeps the filter, Esc clears it |
| `:` | Go to a path (absolute, relative or `~`): Tab and Shift-Tab complete, Enter goes there or launches the ROM |
| `~` | Go to `roms.dir` (a notice says how to set one if it isn't) |
| `R` | Re-read the directory |
| `i` | Back to the loaded game (Esc too, once nothing is left to close) |
| `?` | Help (in a prompt, `?` is typed instead) |
| Space (the leader) | The menu: these actions, `c` [controls](#controls), "back to game" when a game is loaded, and `q` quit |

Enter on a ROM launches it with its system's core. If that core isn't installed, temui asks, then installs it as `temui core install` does (see [Cores](#cores)), showing progress; Esc cancels. Once a game is running, `e` in TUI mode goes back to the browser and pauses the game, which stays loaded. The browser then opens as a panel over the game, which shows dimmed around it (and, with kitty graphics, darker still behind the list). `i`, or Esc once nothing is left to close, returns to it, resuming it only if it was running. Launching a different ROM asks first; the game you leave gets its resume state and save written (see [Saves and states](#saves-and-states)), so launching it again picks up where you were. Quitting works as in `play`.

Directories are read in the background, so a slow network mount never freezes temui: after a moment a "Reading…" notice appears, and Esc gives up on it. If the remembered directory (or `roms.dir`) is gone or doesn't answer within 3 s, the browser opens the working directory instead and says so. The last launch directory is remembered in `state.json` (see [Configuration](#configuration)).

Names are shown as they are, except that control characters, invalid UTF-8 and bidi overrides are shown escaped and dimmed (`\e`, `\x8f`, `\u{202E}`), so a file name can't disturb the screen. Hidden files and other file types (including `.zip`) aren't listed.

Browsing, launching, switching between snes9x and gambatte in one process, installing a missing core and a stuck network mount were verified in Rex ([results](docs/bench/08-browser.md)).

## Playing a game

`temui play` loads a core and a ROM and draws the game in the current terminal, using the renderer `temui detect` would pick, and plays its sound on the system's default output device. At 1× emulation is paced by the audio buffer (about 64 ms of it, set by `audio.buffer_ms`), so it follows the sound card's clock and never crackles from drift; paused, at other speeds, or with no audio, a wall-clock timer paces it. Drawing is decoupled from emulation, so at high speed temui emulates every frame but draws at most `--present-fps` of them.

```sh
temui play game.sfc                       # the installed core for .sfc (snes)
temui play game.sfc --core snes9x --speed 4 --present-fps 30 --overlay
temui play game.sfc --core ./snes9x_libretro.dylib
temui play testdata/testcore.rom --core zig-out/lib/temui_test_libretro.dylib --renderer halfblock
```

| Option | |
| --- | --- |
| `--core <name\|path>` | The core: an installed core or system (`snes9x`, `snes`), or a library path (anything containing `/` or `\`, or ending in `.so`, `.dylib` or `.dll`), used as is. Default: the system for the ROM's extension (`.sfc`/`.smc`, `.nes`, `.gb`, `.gbc`). An installed core is checked against its pinned hash before it loads |
| `--speed <x>` | Starting speed: a multiple such as `0.25` or `4`, or `max` for unthrottled (default 1) |
| `--present-fps <f>` | Draw at most `<f>` frames per second (default: the core's fps) |
| `--overlay` | Start with the detailed stats in the status line: presented fps, bytes/s, encode and write time per second, lag, and the estimated sound delay with its underrun and overrun counts |
| `--no-audio` | Don't open an audio device: play silently, paced by the wall clock |
| `--paused` | Start paused, showing the first frame |
| `--duration <s>` | Quit after `<s>` seconds |
| `--state <state>` | Start in this save state instead of the resume state: `1`–`9` (a slot), `quick`, `resume`, a named state, or an absolute path to a state file (see [Saves and states](#saves-and-states)) |
| `--renderer <name>` | `kitty`, `halfblock`, `ascii` or `auto` (default) |
| `--keyboard <mode>` | `auto` (default: the kitty keyboard protocol if the terminal reports it, else game input is disabled), `kitty` (push the protocol even if detection didn't see it) or `legacy` (game input without releases, for automation: see below). Ignored on Windows, which always uses console input |
| `--mode-key <chord>` | The Ctrl chord that switches between game mode and TUI mode (default `ctrl-]`): `ctrl-a`…`ctrl-z` (not `ctrl-c`), `ctrl-[`, `ctrl-]`, `ctrl-\`, `ctrl-^`, `ctrl-tab`, `ctrl-enter`, `ctrl-backspace` or `ctrl-esc` (`ctrl+` works too) |
| `--option`, `--system-dir`, `--save-dir` | As for `run` |

The bottom row is a status line: the mode (`GAME` or `TUI`, plus a flag: `LEGACY` with `--keyboard legacy`, or `GAME MODE DISABLED` in white on red), the ROM and core (or the detailed stats, toggled with `o`), then the audio (`vol 80%`; `mute 80%` with the kept volume struck through; or `no audio` when there is no sound; 󰕾 `80%` and 󰖁 `80%` with Nerd Font icons) and the emulated fps and speed. The audio item shows the setting, so it still reads `vol 80%` while paused or fast-forwarding. A narrow window cuts the right end first, so the fps and speed go before the audio.

### Keys

temui is modal, like vim. `play` starts in **game mode** (vim's insert mode), where keys go to the game. The **mode key** switches to **TUI mode** (normal mode), where the game pauses, dimmed so it's clear it isn't taking input, and keys control temui. The mode key is Esc where the terminal reports key releases (the kitty keyboard protocol, the Windows console), and Ctrl-] everywhere, and it toggles: pressed in TUI mode, it goes back to the game. With the menu or a prompt open, Esc closes that first. Space (the leader, `input.leader` in the [config](#configuration)) opens the leader menu in either mode; in game mode the game stays bright and in game mode, its buttons released until the menu closes.

Game mode, controller 1's default keys (see [Controls](#controls) to change them):

| Key | NES, Game Boy | SNES, RetroPad |
| --- | --- | --- |
| `e` `s` `d` `f` | Up, Left, Down, Right | same |
| `l` `k` | A, B | same |
| `i` `j` | — | X, Y (a SNES diamond: X top, Y left, B bottom, A right) |
| `a` `;` | — | L, R |
| `h` `g` | Start, Select | same |
| `+` or `=`, `-`, `0` | Faster, slower, normal speed, as in TUI mode (not buttons) | same |
| Space | The leader menu, staying in game mode (not a button) | same |
| Ctrl-S, Ctrl-L | Quick save, quick load (not buttons; see [Saves and states](#saves-and-states)) | same |
| `.` | Step one frame, while paused (Space `p`); a button held meanwhile applies to the stepped frame | same |

Keys are matched by the character they type, with Shift ignored, and never with Ctrl, Alt or Super held. On a non-US layout, Ctrl-] may be awkward to type or not reach the terminal at all: pick another chord with `--mode-key` (`input.mode_key` in the config).

TUI mode:

| Key | |
| --- | --- |
| `p` | Stay paused when you go back to the game (the status line says `paused (p)`); `p` again undoes it |
| `.` | Step one frame; hold it to step at the key-repeat rate |
| `+` or `=`, `-`, `0` | Faster, slower, normal speed (0.25×, 0.5×, 1×, 2×, 4×, 8×, max) |
| `o` | Show / hide the detailed stats |
| `i`, Enter, the mode key | Back to the game |
| `e` | Back to the ROM browser, pausing the game (only when started from the browser) |
| Space | The leader menu: `p`, `.`, `o`, `i` and `e` as here, `f` framerate, `a` audio, `c` [controls](#controls), `s` save state, `l` load state, `r` reset and `q` quit / close; Space or Esc closes it |

**Framerate.** Space `f` opens the framerate menu, for this game: `+` or `=`, `-` and `0` change its speed, `p` pauses or resumes, and `.` steps one frame while paused. Its `s` opens the sync menu, whose same keys act on **every running temui**, headless runs included: `+` and `-` move each one step from its own speed, `0` sets them all to 1×, `p` pauses them all if any is running and otherwise resumes them all, and `.` steps those that are paused. Both menus stay open after each key, so `p` then `.` `.` `.` walks through frames; Esc or Space goes back one menu. A notice says how many instances changed, were skipped (running, for `.`; covered by another screen, for `.` and resuming) or failed.

**Audio.** Sound plays at 1× only: pausing, stepping, other speeds and the ROM browser are silent, and every change fades in or out over a few milliseconds, so there are no pops. Space `a` opens the audio menu, which shows the volume: `m` mutes or unmutes, `k` (or ↑) raises the volume by 20 points (`audio.step`), `j` (or ↓) lowers it (either one also unmutes, stepping from the volume kept while muted), and Esc or Space closes it. The volume and mute are remembered between runs (100 %, unmuted, the first time); `audio.volume = 60` starts at 60 % instead. With no device, or one that stops, the game goes on silently and the menu and the log say why. Audio plays on the machine temui runs on, so over SSH it plays on the remote host. Pacing and sound were verified in Ghostty and Rex ([results](docs/bench/09-audio.md)).

The game runs only in game mode: TUI mode pauses it, and Space `p` in game mode pauses or resumes it there. While it is paused, `.` steps one frame in either mode, so you can step through a game frame by frame, holding its buttons as you go. If game input is disabled (below), TUI mode doesn't pause, and `p` pauses and resumes the game.

Space `r` presses the console's reset button, after a confirmation (progress since the last in-game save is lost). The game's save is written first. The game keeps its paused or running state.

Space `q` opens the quit menu: `q` quits temui, and over a game launched from the ROM browser `r` closes the ROM and goes back to the browser. Ctrl-C twice within 3 s also quits, from anywhere (the first shows a prompt; the game keeps running meanwhile). Quitting or closing writes a resume state, and the next launch picks up there (see [Saves and states](#saves-and-states)). If temui stops responding (a core stuck in a loop, or a terminal that stopped reading), two Ctrl-Cs quit at once with exit code 130.

**Game input needs key releases.** Holding a button means knowing when the key goes up, and only the [kitty keyboard protocol](https://sw.kovidgoyal.net/kitty/keyboard-protocol/) (Ghostty, kitty, WezTerm, Rex, foot) and the Windows console report releases. Elsewhere (tmux, Terminal.app, a terminal reached over a slow link) game input is **disabled**: `play` starts in TUI mode with a red `GAME MODE DISABLED` flag, and `i`, Enter and the mode key ask the terminal for the protocol again: if it is there, game mode starts; if not, a notice says why. Everything else (pause, speed, stats, the menu, quitting) works. If your terminal has the protocol but detection missed it, try `--keyboard kitty`. If the protocol stops working mid-game (keys start arriving without releases), temui asks the terminal whether the protocol is still on. If it is not, temui releases every button, pauses, and says so in a box; `i` checks again later.

**`--keyboard legacy`** is for automation, such as scripted key presses into a pty: game input works without releases, each key press holding its button for a fixed 100 ms. To keep holding, resend the key within 100 ms (a held key's auto-repeat does this, but only for the last key pressed, and only after the repeat delay). A `LEGACY` flag shows in the status line. Esc isn't the mode key on this path; use Ctrl-].

**Pasting** does nothing on macOS and Linux: temui turns on bracketed paste and discards whatever is pasted, so pasted text never reads as key presses. On Windows a paste arrives as ordinary key events and does act on the game.

Holding and releasing keys was verified in Ghostty and Rex, and game input disabled in Terminal.app and under GNU screen ([results](docs/bench/06-keyboard.md)). kitty and WezTerm are covered by the protocol tests only.

On exit temui prints a summary (`N frames in S s: emu X fps, presented Y fps`, then an audio line with the device rate and the underrun and overrun counts). Resizing the terminal refits the picture. Anything a core prints to stdout or stderr goes to the log (as `core: stdio: …`), never to the screen; snes9x, for example, prints `Map_HiROMMap` while loading a HiROM game. Pacing and decoupling were measured in Ghostty and Rex: see [the verification results](docs/bench/05-play-loop.md).

**Windows:** `play` is built and tested in CI only, not run in a real console. Pacing uses a high-resolution waitable timer, resizes come from console window events, and keys are read as console key events with real releases. Output that a core writes to stdout or stderr is **not** contained on Windows yet and can corrupt the display.

## Saves and states

temui keeps a game's own save (its battery-backed SRAM) and save states for you, so quitting never loses your place.

**Game saves** load when the game starts and are written within 10 s of the game changing them (`saves.autosave_interval`), and again on reset, on switching ROMs and on quitting. So killing temui loses at most those few seconds of in-game saving. The files are raw `.srm`, the same as RetroArch's, so they copy in and out. A `.srm` beside the ROM isn't used: to bring one in, run `temui saves import game.sfc` (or `temui saves import game.sfc old/game.srm`); it says where saves now live, and asks before replacing a save there (`--force` doesn't ask).

**Save states** freeze the whole console. Space `s` opens the save menu and Space `l` the load menu, in game or TUI mode: `1`–`9` save to or load that slot (each line shows when it was saved, or `empty`), and `e` opens the named states. Saving into a slot replaces what was there without asking. Ctrl-S quick-saves and Ctrl-L quick-loads, at once (`input.quick_save`, `input.quick_load`; each must be a Ctrl chord or a function key, and isn't sent to the game). The menus don't pause the game, so for an exact frame, pause first (Space `p`, or TUI mode) and step with `.`. A state is refused, with a notice, if it is from another ROM or another core, or the file is damaged; the game is left as it was.

**Named states.** `e` in either menu opens a list of the game's named states, newest first, over the paused game:

| Key | |
| --- | --- |
| `j` `k`, ↓ ↑, `g` `G`, Home End, PgDn PgUp, Ctrl-D Ctrl-U | Move |
| `/` | Filter; Enter keeps it, Esc clears it |
| Enter | Load the selected state (load menu), or save over it after asking (save menu) |
| `n` | Type a new name (save menu) |
| `d` | Delete the selected state (asks first) |
| `?` | Help |
| Esc, Space (the leader) | Close |

From the save menu it opens with a name prompt: type a name and press Enter (it asks before replacing a state of that name). Tab completes the name from the list and pressing it again cycles through the matches (Shift-Tab backwards); ↑ ↓ move the selection; Esc leaves the prompt for the list. Names are up to 64 characters, and can't contain `/ \ : * ? " < > |`, start with `.`, or end with a space or `.`. Whether `Boss` and `boss` are one state is up to the filesystem (usually one on macOS and Windows, two on Linux).

**Resume.** Quitting a game (Space `q` `q`, Ctrl-C twice, closing the terminal window, `kill`) or closing it (Space `q` `r`) saves its state as `resume.state` and its game save, and the next time you open that ROM (`play`, the browser, `roms.open_last`) it starts there with a "Resumed" notice. Switching to another ROM in the browser does the same for the one you leave. `saves.resume = false` turns this off. `--state` starts somewhere else for one launch, leaving the resume state alone:

```sh
temui play game.sfc --state 3             # slot 3
temui play game.sfc --state boss          # the named state "boss"
temui play game.sfc --state ~/states/x.state
temui run --headless --rom game.sfc --frames 60 --state quick
```

A missing or refused state is an error (exit 1), never a silent fresh start.

**Where they live.** Under `saves.dir` if you set it, else the data directory:

| OS | Directory |
| --- | --- |
| Linux | `$XDG_DATA_HOME/temui` (default `~/.local/share/temui`) |
| macOS | `~/Library/Application Support/temui` |
| Windows | `%APPDATA%\temui` |

```
saves/<system>/<rom>.srm                  the game save (system: snes, nes, gb, gbc; rom: the file name without its extension)
states/<system>/<rom>/slot1.state …       slot1–slot9, quick, resume
states/<system>/<rom>/named/<name>.state
```

Each file is written whole (to a temporary file, then renamed) on a background thread, so saving never stutters the game, and the file it replaces is kept beside it as `.bak` (`game.srm.bak` holds the save as it was when you started playing). To undo a save or a load, copy the `.bak` back by hand.

Things to know:
- Game saves are keyed by system and ROM file name, as in RetroArch: two ROMs with the same name share one.
- A save state includes the game save. Loading an older state takes the game save back to that point too, and it is then written. After a crash, the next launch resumes from the last time you *quit*, so in-game saves made since then are replaced (`.srm.bak` still has them).
- Two temui processes playing the same ROM: the last write wins.

## Controls

Each system has its own controls: `snes`, `nes`, `gb` (Game Boy and Game Boy Color) and `retropad`, the full RetroPad, for a ROM whose extension temui doesn't know, played with a core given as a path (the test core, for one). The system comes from `--core` when it names a system or a known core, else from the ROM's extension. A system has one or more **controllers**; controller 1 is the core's first port, controller 2 its second, and so on. Each button of a controller has at most one key, or none, and a key is bound to at most one button of a system.

| System | Buttons | Controllers (default, max) |
| --- | --- | --- |
| `snes` | Up, Down, Left, Right, A, B, X, Y, L, R, Start, Select | 2, 5 (multitap) |
| `nes` | Up, Down, Left, Right, A, B, Start, Select | 2, 4 (Four Score) |
| `gb` | the same as `nes` | 1, 2 (SameBoy's link mode; with gambatte controller 2 does nothing) |
| `retropad` | the same as `snes` | 1, 8 |

Controller 1 starts with the keys above; the other controllers start unbound. A controller beyond the console's own count reaches the core's port, but whether the core reads it (snes9x's multitap, for one) is the core's choice: temui doesn't select port devices yet.

**The controls screen.** Space `c` opens it, from the browser (at the list of systems) or over a game (at the game's system), drawn like the browser: a panel over a loaded game, which pauses while it is open and resumes on close if it was running. Closing it returns where it was opened. Every change applies at once, to the running game too, and is saved at once.

| Key | |
| --- | --- |
| `j` `k`, ↓ ↑ | Down, up |
| `l`, →, Enter | Open the system (in the list) |
| `H` `L`, Shift-Tab Tab | The previous, next controller (tabs across the top) |
| Enter | Bind the selected button: press the key. Esc cancels |
| Backspace, Delete | Unbind the selected button |
| `a` | Add a controller, unbound (up to the system's maximum) |
| `d` | Remove the last controller (asks first when it has bindings; at least one stays) |
| `R` | Reset the system to the built-in controls, taking it out of `controls.lua` (asks first) |
| `h`, ← | Back to the list of systems |
| `?` | Help |
| Esc | Back one layer; closes the screen from the list |
| Space (the leader) | Close the screen, from anywhere but the binding prompt |

In the binding prompt, a key that can't be bound is refused with the reason, and the prompt waits for another. Bindable: printable characters, Space (when it isn't the leader), Enter, Tab, Backspace, the arrows, Home, End, PgUp, PgDn, Insert, Delete, F1–F12, and Left and Right Shift. Not: Esc, Ctrl-C, the leader, the mode key, the speed keys (`+`, `=`, `-`, `0`), Ctrl, Alt, Super or Caps Lock alone, or a chord (a key with Ctrl, Alt or Super). A leader or mode key that is a Ctrl chord arriving as a plain key without the kitty keyboard protocol (Ctrl-I as Tab, Ctrl-M as Enter, …) also reserves that key. A key already bound to another button asks to move it there, leaving that button unbound. Left and Right Shift can be captured only where the terminal reports a modifier pressed alone (the kitty keyboard protocol, the Windows console), not on `--keyboard legacy`.

**`controls.lua`.** temui saves the remaps to `controls.lua` beside the config in use (`config.lua`'s directory, or `--config`'s), a Lua module returning a table of the same shape as the config's `controls` section. `config.lua` loads it with `controls = require "controls"`; with no `config.lua` at all, temui loads it itself. With `--no-config`, remaps last only until temui quits, and the screen says so; it also warns when `config.lua` doesn't require `"controls"`, and marks a system whose `config.lua` value overrides `controls.lua`'s. temui rewrites the file whole on each change, through a temporary file and a rename, keeping the values you edit by hand but not your comments. A save that fails (a read-only directory, a full disk) keeps the change for the session and says so in a box. Two temui processes saving at once: the last write wins.

## Configuration

temui reads one config file when it starts, `config.lua`: a [Lua](https://www.lua.org/) file that returns a table. Every key is optional, and with no file temui uses its defaults. Changes apply at the next start. temui never writes `config.lua`; the controls you remap go in `controls.lua` beside it, which `config.lua` loads (see [Controls](#controls)).

```sh
temui config init                 # write config.lua and controls.lua templates (--force: replace them)
temui config check                # validate it (exit 1 on errors); or check another file
temui config path                 # print the path and whether it exists
temui --no-config                 # ignore it for this run
temui play game.sfc --config ~/temui-demo.lua
```

| OS | Path |
| --- | --- |
| Linux, macOS | `$XDG_CONFIG_HOME/temui/config.lua` (default `~/.config/temui/config.lua`) |
| Windows | `%APPDATA%\temui\config.lua` |

```lua
return {
  controls = require "controls",  -- the remaps made in the controls screen
  roms = { dir = "~/roms", open_last = true },
  input = { leader = ",", mode_key = "ctrl-g" },
  audio = { volume = "last", step = 10 },
  video = { renderer = { default = "auto", wezterm = "halfblock" } },
  status_line = {
    icons = "nerdfont",
    game = { right = { "audio", "basic_stats" } },
  },
  log = { level = os.getenv("TEMUI_DEBUG") and "debug" or "info" },
}
```

| Key | Default | |
| --- | --- | --- |
| `roms.dir` | none | The browser's home: it starts there when no ROM has been launched yet, and `~` jumps there. `~` is expanded; a relative path is relative to the working directory |
| `roms.open_last` | `false` | Bare `temui` launches the last ROM played (by the browser or `play`) in game mode. A ROM on the command line wins |
| `input.leader` | `"space"` | The key that opens the menu, in every mode. It always wins over other bindings, and any binding it shadows is named in a notice at startup. A key name: `space`, one printable character (`,`), `f1`–`f12`, `ctrl-<key>` or `ctrl-tab`, `ctrl-enter`, `ctrl-backspace`, `ctrl-esc`; not Esc, Enter, Ctrl-C or the mode key |
| `input.mode_key` | `"ctrl-]"` | The Ctrl chord that switches between game mode and TUI mode: `ctrl-a`…`ctrl-z` (not `ctrl-c`), `ctrl-[`, `ctrl-]`, `ctrl-\`, `ctrl-^`, `ctrl-tab`, `ctrl-enter`, `ctrl-backspace` or `ctrl-esc` (`ctrl+` works too). A chord with `i`, `h`, `j`, `m`, `[`, Tab, Enter, Backspace or Esc may already be a hotkey of your terminal or OS (Ctrl-Tab often switches tabs), or arrive as the plain key in terminals without the kitty keyboard protocol |
| `input.quick_save`, `input.quick_load` | `"ctrl-s"`, `"ctrl-l"` | Quick save and quick load, in game and TUI mode: a Ctrl chord or `f1`–`f12`, different from the leader, the mode key and each other |
| `audio.volume` | `"last"` | `"last"`: the volume and mute from the last run. A number 0–100: start there, unmuted (changes are still remembered, for `"last"`) |
| `audio.step` | `20` | Percent per volume up or down press, 1–100; the volume stops at 0 and 100 |
| `audio.buffer_ms` | `64` | Milliseconds of sound kept buffered, 1–200. Less is a shorter delay; more survives longer hiccups. If the detailed stats count underruns, raise it. Below about half of `audio.period_ms` the sound can't play without gaps |
| `audio.period_ms` | `10` | Milliseconds of sound the device is asked to take at a time, 1–20; it may take another amount |
| `video.renderer` | `"auto"` | `kitty`, `halfblock`, `ascii` or `auto`; or a table of terminal = renderer with an optional `default`, matched case-insensitively on the terminal's name (XTVERSION, else `TERM_PROGRAM`) |
| `video.present_fps` | the core's fps | Draw at most this many frames per second: a number, or a table of system = number (`snes`, `nes`, `gb`, `retropad`) with an optional `default`, such as `{ snes = 60.1, nes = 60.1 }` |
| `emulation.speed` | `1` | Starting speed: a multiple such as `0.25` or `4`, or `"max"` |
| `status_line.icons` | `"auto"` | `"nerdfont"` (󰕾/󰖁 for the audio), `"ascii"`, or `"auto"`: Nerd Font icons in Ghostty, Rex, kitty 0.36+ and WezTerm, which ship the symbols |
| `status_line.game`, `status_line.browser` | the layouts shown by `config init` | Component lists for `left`, `center` and `right` (a segment left out keeps its default): `mode`, `flags`, `hint`, `game`, `audio`, `counts`, `detailed_stats`, `basic_stats` |
| `controls.snes`, `controls.nes`, `controls.gb`, `controls.retropad` | the [defaults](#controls) | The system's controllers, a list of `{ keys = { button = key } }` (see below) |
| `saves.dir` | the data directory | Where game saves and save states live (see [Saves and states](#saves-and-states)). `~` is expanded; it must be absolute |
| `saves.autosave_interval` | `10` | Seconds between checks that write a changed game save, 0–86400; `0`: only on reset, switching ROMs and quitting |
| `saves.resume` | `true` | Quitting saves the game's state, and its next launch resumes there; quitting then needs no confirmation |
| `log.level` | `"info"` | `debug`, `info`, `warn` or `err` |
| `cores.buildbot_url` | the libretro nightly buildbot | Where cores are downloaded from (see [Cores](#cores)); `TEMUI_BUILDBOT_URL` overrides it |

**Controls.** Each `controls.<system>` key replaces that system's controls wholesale: the list's length is the controller count (1 to the system's maximum), and a button a controller leaves out is unbound. Buttons are `up`, `down`, `left`, `right`, `a`, `b`, `x`, `y`, `l`, `r`, `start` and `select` (the ones the system has). Keys are `space`, one printable character, `f1`–`f12`, `enter`, `tab`, `backspace`, `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `insert`, `delete` and `lshift`, `rshift` (case-insensitive; a letter is the same key either case). A reserved key (the leader, the mode key, a speed key, Esc), a key that can't be bound, or one key on two buttons is an error naming the key path (`controls.snes[2].keys.a: …`, or `controls.lua: snes[2].keys.a: …` for the file temui writes). A reserved key in `controls.lua` is only a warning, since the reserved key acts first and the binding does nothing: it gets there when the leader changes after a remap was saved, or covers a default key. A shifted US symbol (`!`, `:`, …) is a warning: it matches only where the terminal reports that character itself. To combine the screen's remaps with your own, change the table `require` returns:

```lua
local controls = require "controls"
controls.nes = controls.nes or {
  { keys = { up = "e", down = "d", left = "s", right = "f", a = "l", b = "k", start = "h", select = "g" } },
  { keys = { up = "up", down = "down", left = "left", right = "right", a = "m", b = "n" } },
}
return { controls = controls }
```

**`config init`** writes two files: `config.lua`, with every key at its default commented out and `controls = require "controls"` in effect, and `controls.lua`, with every system's defaults commented out and the reserved keys listed. If either exists, on a terminal it names them and asks once (`y` replaces, anything else changes nothing and exits 1); without a terminal it refuses (exit 1) unless you pass `--force`. Replacing renames each existing file to a backup first (`config.lua.bak`, or the first free `config.lua.1.bak`, `config.lua.2.bak`, …), so no backup is overwritten, and prints each backup's path.

**On the command line,** every key with a simple value is also a flag named by its path, which beats the file for that run: `temui --emulation.speed 2`, `temui play game.sfc --audio.volume=40 --input.leader f1`. Booleans take a value (`--roms.open_last true`). `play` and bare `temui` take every key; `run` and `saves` take only `--log.level`, `--cores.buildbot_url` and `--saves.dir`, and `core` only the first two. The older flags still work: `--speed`, `--present-fps`, `--renderer`, `--mode-key` and `--verbose` (`--log.level debug`). `temui --help` lists the keys. Order of precedence: flags, then the file, then the defaults; the log records each value and where it came from.

**Errors.** A config with a syntax or runtime error (shown as `file:line: message`), or a value of the wrong type (`input.leader: expected a key name …, got 42`), stops temui before it touches the terminal, with every error listed on stderr and exit code 2. A key temui doesn't know is only a warning, with the nearest known key suggested: it goes to the log, `temui config check` and a notice in the status line, so a config written for a newer temui still loads. On the command line an unknown key is an error. `temui run` checks the whole file but uses only `log.level`, `cores.buildbot_url` and `saves.dir` (to find a `--state`) from it, so your config can't change a scripted run.

**Lua.** The standard libraries are available (it is your own code, as in Neovim or WezTerm), so a config can compute values and read the environment (`os.getenv`). `require("keys")` loads `keys.lua` or `keys/init.lua` from the config's own directory, and nowhere else; C modules can't be loaded. `require "controls"` returns `{}` while there is no `controls.lua`, so a config can load it before the first remap. A `controls.lua` with errors stops temui as `config.lua` would (exit 2), even when `config.lua` doesn't require it, and is never overwritten. `print` and `io.write` go to the log, never the screen. A config that runs longer than 1 s is stopped with an error naming the line. What that can't stop (a blocking call such as `os.execute` or `io.popen`, a finalizer, a very slow pattern) has 10 s, then temui exits with an error; a command the config started may keep running. One limit: files a config opens itself (`io.open`, `dofile`) go through C's `fopen`, so a path with non-ASCII characters may fail on Windows.

**State.** What temui remembers by itself (the last launch directory, the last ROM played and its core, the audio level and mute) goes in `state.json`, never in `config.lua`, in the per-user state directory: `$XDG_STATE_HOME/temui` (default `~/.local/state/temui`), `~/Library/Application Support/temui`, or `%LOCALAPPDATA%\temui`. It is safe to delete. `temui run` never reads or writes it. An older `browser-state.json` there is still read for the directory, and left in place.

## Running a core headless

`temui run --headless` runs a game without a display, sound or keyboard, as fast as possible unless `--speed` says otherwise (unthrottled, it keeps one CPU core busy; try `--speed 1`). With `--frames N` it ends after N frames, else it runs until it is killed or interrupted (Ctrl-C). It can write frames out as PPM images. `--core` works as for `play`.

```sh
temui run --headless --core snes9x --rom game.sfc --frames 600 \
    --dump-ppm frames/ --dump-every 60 --option snes9x_region=ntsc
```

While it runs it listens on a control socket in a per-user runtime directory (`--name` gives it a name there, `--paused` starts it before the first frame, `--no-server` turns this off). Without a usable runtime directory it warns and runs on; a name that another live instance has is an error.

`temui attach <session>` shows a running instance in the current terminal, with its sound; `temui ls` lists them, and `<session>` is an id, the start of one, a name or a pid. It changes nothing about the game: a paused one stays paused. `--fps N` limits how often it draws. Ctrl-C twice closes it, and the game goes on. The keys don't reach the game yet.

```sh
temui run --headless --detach --playable --name mine --rom game.sfc
temui attach mine
```

By default it saves nothing. `--persist <name|dir>` (or `TEMUI_PERSIST`) gives it saves of its own, in a directory or in `runs/<name>` under the save directory: it loads and saves SRAM there, and writes a resume state when it ends. It resumes only with `--state resume`, so that runs start alike. `--state <state>` starts it in a save state, as for `play`; without `--persist` it finds yours by name, and never writes them.

It prints one summary line (core name and version, frames run, final geometry, pixel format). `temui --help` lists every option. `zig build` also builds a small test core, `zig-out/lib/temui_test_libretro.{dylib,so}` (`zig-out/bin/temui_test_libretro.dll` on Windows), which runs with `--rom testdata/testcore.rom`.

## Detecting the terminal

`temui detect` asks the terminal what it supports (kitty graphics and which of its transports work, truecolor, cell size) and prints the renderer temui would use: kitty graphics, half-block, or ASCII. `--json` prints the same as JSON. `--renderer kitty|halfblock|ascii|auto` overrides the choice (`detect`, `play` and `attach` accept it).

```sh
temui detect
temui detect --json --renderer halfblock
```

The terminal is in raw mode only while the queries run (at most about a second, usually a millisecond). When stdin or stdout isn't a terminal, nothing is sent and `auto` picks ASCII without colour. Windows consoles aren't queried: temui uses half-block there.

If temui is killed with `SIGKILL` (`kill -9`) while it owns the screen, it can't restore the terminal. Run `reset` to recover. Other signals (`SIGINT`, `SIGTERM`, `SIGHUP`) and crashes restore it automatically. `SIGTERM` and `SIGHUP` (closing the terminal window) first save the game and its resume state, as quitting does, unless that takes over a second or a second signal arrives.

## Logs

temui never logs to stdout (it carries the terminal graphics). Each process writes its own file, `temui-<UTC start>-<pid>.log`, into:

| OS | Directory |
| --- | --- |
| Linux | `$XDG_STATE_HOME/temui/logs` (default `~/.local/state/temui/logs`) |
| macOS | `~/Library/Logs/temui` |
| Windows | `%LOCALAPPDATA%\temui\logs` |

Files roll over at 5 MB, and the newest 20 (up to 50 MB in total) are kept. The level is `log.level` in the [config](#configuration) (`info` by default); `--verbose` (`--log.level debug`) logs at debug level; `--log-file <path>` appends to one file instead. `temui --help` shows the directory.

## License

[MIT](LICENSE). temui never bundles or links libretro cores; they are downloaded separately (`temui core install`) and keep their own licenses.

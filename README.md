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

Pre-alpha: temui can download and pin a core (see [Cores](#cores)), browse your ROMs and launch them (see [Browsing ROMs](#browsing-roms)), and play a game in the terminal with the keyboard and sound (see [Playing a game](#playing-a-game)). There is no saving yet. The browser offers to install a missing core; `play` doesn't. It can also run a core headless and dump frames to image files (see [Running a core headless](#running-a-core-headless)).

- [Architecture decisions](docs/decisions.md): what was chosen and why (D1–D15).
- [Roadmap](docs/roadmap.md): ordered work items, each with a seed prompt in [`docs/roadmap/`](docs/roadmap/).

## Building

The Zig version is pinned in [`mise.toml`](mise.toml); install it with [mise](https://mise.jdx.dev/).

```sh
mise install                              # install the pinned Zig
zig build                                 # native binary: zig-out/bin/temui
zig build test                            # unit tests
zig build cross -Doptimize=ReleaseSafe    # all six targets: zig-out/<os>-<arch>/ (macOS host)
zig build cross-linux cross-windows -Doptimize=ReleaseSafe   # the four that build on any host
zig build bench                           # renderer benchmarks: zig-out/bin/temui-bench
```

The two macOS targets need the macOS SDK (for Core Audio's headers, used by miniaudio), so they build only on a Mac; `cross-macos` builds just those. Linux and Windows build from any host.

`temui-bench encode` times each renderer backend without a terminal; `temui-bench live` draws in the current terminal at a paced 60 fps and reports frame rate, frame-interval p99 and CPU (`temui-bench --help`).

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

**Network.** HTTPS uses the system's certificate store, with no fallback to unverified TLS. `https_proxy`, `HTTPS_PROXY` and `all_proxy` are honored; `NO_PROXY` is not. `TEMUI_BUILDBOT_URL` replaces the base URL (default `https://buildbot.libretro.com/nightly`) for a mirror; it must be `https://`, and signatures are still checked. Connecting times out after 15 s, and a download stalled for 30 s fails. When stderr is a terminal, a progress line shows while downloading.

## Browsing ROMs

Run `temui` with no arguments in a terminal to open the ROM browser. It shows one directory at a time, its subdirectories and then its ROM files (`.sfc`/`.smc`, `.nes`, `.gb`, `.gbc`, each shown with its system), and starts in the directory you last launched a ROM from, or the working directory the first time.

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
| `R` | Re-read the directory |
| `i` | Back to the loaded game (Esc too, once nothing is left to close) |
| `?` | Help (in a prompt, `?` is typed instead) |
| Space | The menu: these actions, "back to game" when a game is loaded, and `q` quit |

Enter on a ROM launches it with its system's core. If that core isn't installed, temui asks, then installs it as `temui core install` does (see [Cores](#cores)), showing progress; Esc cancels. Once a game is running, `e` in TUI mode goes back to the browser and pauses the game, which stays loaded. The browser then opens as a panel over the game, which shows dimmed around it (and, with kitty graphics, darker still behind the list). `i`, or Esc once nothing is left to close, returns to it, resuming it only if it was running. Launching a different ROM asks first, since its progress isn't saved. Quitting asks first, as in `play`.

Directories are read in the background, so a slow network mount never freezes temui: after a moment a "Reading…" notice appears, and Esc gives up on it. If the remembered directory is gone or doesn't answer within 3 s, the browser opens the working directory instead and says so. The only thing remembered is the last launch directory, in `browser-state.json` in the per-user state directory (`$XDG_STATE_HOME/temui`, default `~/.local/state/temui`; `~/Library/Application Support/temui`; `%LOCALAPPDATA%\temui`).

Names are shown as they are, except that control characters, invalid UTF-8 and bidi overrides are shown escaped and dimmed (`\e`, `\x8f`, `\u{202E}`), so a file name can't disturb the screen. Hidden files and other file types (including `.zip`) aren't listed.

Browsing, launching, switching between snes9x and gambatte in one process, installing a missing core and a stuck network mount were verified in Rex ([results](docs/bench/08-browser.md)).

## Playing a game

`temui play` loads a core and a ROM and draws the game in the current terminal, using the renderer `temui detect` would pick, and plays its sound on the system's default output device. At 1× emulation is paced by the audio buffer (about 64 ms of it), so it follows the sound card's clock and never crackles from drift; paused, at other speeds, or with no audio, a wall-clock timer paces it. Drawing is decoupled from emulation, so at high speed temui emulates every frame but draws at most `--present-fps` of them.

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
| `--overlay` | Start with the detailed stats in the status line: presented fps, bytes/s, encode and write time per second, lag, and buffered audio with its underrun and overrun counts |
| `--no-audio` | Don't open an audio device: play silently, paced by the wall clock |
| `--paused` | Start paused, showing the first frame |
| `--duration <s>` | Quit after `<s>` seconds |
| `--renderer <name>` | `kitty`, `halfblock`, `ascii` or `auto` (default) |
| `--keyboard <mode>` | `auto` (default: the kitty keyboard protocol if the terminal reports it, else game input is disabled), `kitty` (push the protocol even if detection didn't see it) or `legacy` (game input without releases, for automation: see below). Ignored on Windows, which always uses console input |
| `--mode-key <chord>` | The chord that leaves game mode (default `ctrl-]`): `ctrl-a`…`ctrl-z`, `ctrl-]`, `ctrl-\` or `ctrl-^`, except `ctrl-c`, `ctrl-h`, `ctrl-i`, `ctrl-j` and `ctrl-m` |
| `--option`, `--system-dir`, `--save-dir` | As for `run` |

The bottom row is a status line: the mode (`GAME` or `TUI`, plus a flag: `LEGACY` with `--keyboard legacy`, or `GAME MODE DISABLED` in white on red), the ROM and core (or the detailed stats, toggled with `o`), then the audio (`vol 80%`; `mute 80%` with the kept volume struck through; or `no audio` when there is no sound) and the emulated fps and speed. The audio item shows the setting, so it still reads `vol 80%` while paused or fast-forwarding. A narrow window cuts the right end first, so the fps and speed go before the audio.

### Keys

temui is modal, like vim. `play` starts in **game mode** (vim's insert mode), where keys go to the game. The **mode key** switches to **TUI mode** (normal mode), where the game keeps running, dimmed so it's clear it isn't taking input, and keys control temui. The mode key is Esc where the terminal reports key releases (the kitty keyboard protocol, the Windows console), and Ctrl-] everywhere, and it toggles: pressed in TUI mode, it goes back to the game. With the menu or a prompt open, Esc closes that first. Space opens the leader menu in either mode; in game mode the game stays bright and in game mode, its buttons released until the menu closes.

Game mode, one RetroPad for SNES, NES and Game Boy alike (remapping arrives in roadmap 11):

| Key | RetroPad |
| --- | --- |
| `e` `s` `d` `f` | Up, Left, Down, Right |
| `l` `k` `i` `j` | A, B, X, Y (a SNES diamond: X top, Y left, B bottom, A right) |
| `a` `;` | L, R |
| `h` | Start |
| `g` | Select |
| `+` or `=`, `-`, `0` | Faster, slower, normal speed, as in TUI mode (not RetroPad buttons) |
| Space | The leader menu, staying in game mode (not a RetroPad button) |

Keys are matched by the character they type, with Shift ignored, and never with Ctrl, Alt or Super held. On a non-US layout, Ctrl-] may be awkward to type or not reach the terminal at all: pick another chord with `--mode-key`.

TUI mode:

| Key | |
| --- | --- |
| `p` | Pause / resume |
| `.` | Step one frame (while paused) |
| `+` or `=`, `-`, `0` | Faster, slower, normal speed (0.25×, 0.5×, 1×, 2×, 4×, 8×, max) |
| `o` | Show / hide the detailed stats |
| `i`, Enter, the mode key | Back to the game |
| `e` | Back to the ROM browser, pausing the game (only when started from the browser) |
| Space | The leader menu: lists these keys, `a` audio, `r` reset and `q` quit; Space or Esc closes it |

**Audio.** Sound plays at 1× only: pausing, stepping, other speeds and the ROM browser are silent, and every change fades in or out over a few milliseconds, so there are no pops. Space `a` opens the audio menu, which shows the volume: `m` mutes or unmutes, `k` (or ↑) raises the volume by 20 %, `j` (or ↓) lowers it (either one also unmutes, stepping from the volume kept while muted), and Esc or Space closes it. Volume starts at 100 % and isn't remembered between runs yet. With no device, or one that stops, the game goes on silently and the menu and the log say why. Audio plays on the machine temui runs on, so over SSH it plays on the remote host. Pacing and sound were verified in Ghostty and Rex ([results](docs/bench/09-audio.md)).

Space `r` presses the console's reset button, after a confirmation (progress since the last in-game save is lost). The game keeps its paused or running state.

Quitting always asks first, because nothing is saved yet: Space `q` then Enter, or Ctrl-C twice within 3 s from anywhere (the first shows a prompt; the game keeps running meanwhile). If temui stops responding (a core stuck in a loop, or a terminal that stopped reading), two Ctrl-Cs quit at once with exit code 130.

**Game input needs key releases.** Holding a button means knowing when the key goes up, and only the [kitty keyboard protocol](https://sw.kovidgoyal.net/kitty/keyboard-protocol/) (Ghostty, kitty, WezTerm, Rex, foot) and the Windows console report releases. Elsewhere (tmux, Terminal.app, a terminal reached over a slow link) game input is **disabled**: `play` starts in TUI mode with a red `GAME MODE DISABLED` flag, and `i`, Enter and the mode key ask the terminal for the protocol again: if it is there, game mode starts; if not, a notice says why. Everything else (pause, speed, stats, the menu, quitting) works. If your terminal has the protocol but detection missed it, try `--keyboard kitty`. If the protocol stops working mid-game (keys start arriving without releases), temui asks the terminal whether the protocol is still on. If it is not, temui releases every button, pauses, and says so in a box; `i` checks again later.

**`--keyboard legacy`** is for automation, such as scripted key presses into a pty: game input works without releases, each key press holding its button for a fixed 100 ms. To keep holding, resend the key within 100 ms (a held key's auto-repeat does this, but only for the last key pressed, and only after the repeat delay). A `LEGACY` flag shows in the status line. Esc isn't the mode key on this path; use Ctrl-].

**Pasting** does nothing on macOS and Linux: temui turns on bracketed paste and discards whatever is pasted, so pasted text never reads as key presses. On Windows a paste arrives as ordinary key events and does act on the game.

Holding and releasing keys was verified in Ghostty and Rex, and game input disabled in Terminal.app and under GNU screen ([results](docs/bench/06-keyboard.md)). kitty and WezTerm are covered by the protocol tests only.

On exit temui prints a summary (`N frames in S s: emu X fps, presented Y fps`, then an audio line with the device rate and the underrun and overrun counts). Resizing the terminal refits the picture. Anything a core prints to stdout or stderr goes to the log (as `core: stdio: …`), never to the screen; snes9x, for example, prints `Map_HiROMMap` while loading a HiROM game. Pacing and decoupling were measured in Ghostty and Rex: see [the verification results](docs/bench/05-play-loop.md).

**Windows:** `play` is built and tested in CI only, not run in a real console. Pacing uses a high-resolution waitable timer, resizes come from console window events, and keys are read as console key events with real releases. Output that a core writes to stdout or stderr is **not** contained on Windows yet and can corrupt the display.

## Running a core headless

`temui run --headless` loads a core and a ROM, runs a fixed number of frames as fast as possible, and can write frames out as PPM images. It is a test harness for the libretro host. `--core` works as for `play`.

```sh
temui run --headless --core snes9x --rom game.sfc --frames 600 \
    --dump-ppm frames/ --dump-every 60 --option snes9x_region=ntsc
```

It prints one summary line (core name and version, frames run, final geometry, pixel format). `temui --help` lists every option. `zig build` also builds a small test core, `zig-out/lib/temui_test_libretro.{dylib,so}` (`zig-out/bin/temui_test_libretro.dll` on Windows), which runs with `--rom testdata/testcore.rom`.

## Detecting the terminal

`temui detect` asks the terminal what it supports (kitty graphics and which of its transports work, truecolor, cell size) and prints the renderer temui would use: kitty graphics, half-block, or ASCII. `--json` prints the same as JSON. `--renderer kitty|halfblock|ascii|auto` overrides the choice (`detect` and `play` accept it).

```sh
temui detect
temui detect --json --renderer halfblock
```

The terminal is in raw mode only while the queries run (at most about a second, usually a millisecond). When stdin or stdout isn't a terminal, nothing is sent and `auto` picks ASCII without colour. Windows consoles aren't queried: temui uses half-block there.

If temui is killed with `SIGKILL` (`kill -9`) while it owns the screen, it can't restore the terminal. Run `reset` to recover. Other signals (`SIGINT`, `SIGTERM`, `SIGHUP`) and crashes restore it automatically.

## Logs

temui never logs to stdout (it carries the terminal graphics). Each process writes its own file, `temui-<UTC start>-<pid>.log`, into:

| OS | Directory |
| --- | --- |
| Linux | `$XDG_STATE_HOME/temui/logs` (default `~/.local/state/temui/logs`) |
| macOS | `~/Library/Logs/temui` |
| Windows | `%LOCALAPPDATA%\temui\logs` |

Files roll over at 5 MB, and the newest 20 (up to 50 MB in total) are kept. `--verbose` logs at debug level; `--log-file <path>` appends to one file instead. `temui --help` shows the directory.

## License

[MIT](LICENSE). temui never bundles or links libretro cores; they are downloaded separately (`temui core install`) and keep their own licenses.

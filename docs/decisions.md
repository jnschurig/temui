# temui — Architecture Decisions

temui is a single-binary, dependency-free, terminal-based [libretro](https://www.libretro.com/) frontend. It plays games interactively, and it also runs headless instances that can be attached, detached, sped up or slowed down, and scripted by bots or agents.

This document records the product-level decisions (D1–D15) and why they were made. Each decision names the [roadmap](roadmap.md) item(s) that implement it or retire its risks. Change a decision by editing it here in a dedicated cycle; roadmap seeds refer to decisions by number and do not copy them.

Status: accepted 2026-11-23. Facts marked *verified* were checked on that date (see [Verified facts](#verified-facts-2026-11-23)).

---

## D1: Language and toolchain — Zig, pinned by mise

**Decision.** Write temui in Zig. Pin the Zig version in a committed `mise.toml` at the repo root (currently `zig = "0.17.1"`). That file is the single source of truth: local development and CI (`jdx/mise-action`) both install from it. `minimum_zig_version` in `build.zig.zon` is kept in sync only as a guard. `zig build` compiles in the C dependencies: `libretro.h` (header only), stb_sprintf (formats the variadic core-log callback, which Zig 0.17.1 cannot define on aarch64-linux or x86_64-windows; added in 03), miniaudio, Lua (the config language, 10), and SDL3 (gamepad subsystem only). TLS and zip extraction come from Zig's std, so there is no OpenSSL or zlib.

**Rationale.** Zig cross-compiles C and Zig code for all six targets from a single host, with no per-target sysroots (except the macOS SDK for miniaudio since 09, below). It interoperates with C headers directly (translated to Zig by the build system's translate-C), so the libretro ABI is used without bindings. It has no GC and no runtime, which suits frame-paced emulation. The author already knows it.

**Alternatives rejected.**
- *Rust:* slow compiles, and cross-building C dependencies (SDL3, miniaudio) per target is more work.
- *Go:* cgo complicates cross-compiling; purego is awkward for callback-heavy C APIs like libretro; GC pauses can cause stutter at 60 fps.
- *C/C++:* no built-in cross-compiling build system; more memory-safety burden.

**Risks / open questions.**
- Zig is pre-1.0. std APIs change between minor versions (0.16 → 0.17 reworked I/O around `std.Io`). Mitigation: pin with mise and upgrade deliberately in a dedicated cycle.
- **macOS targets are built on macOS (09).** miniaudio's Core Audio backend needs Apple's SDK headers at compile time, even though it loads the frameworks at run time. Zig doesn't ship those headers, and they can't be vendored. So the four Linux and Windows targets still cross-compile from any host, but the two macOS targets need a macOS host: `build.zig` adds the SDK's include and framework directories (found with `std.zig.system.darwin.getSdk`, which a native build finds by itself but an explicit `-Dtarget=*-macos` does not). On another host, `zig build cross-macos` (and `cross`) fails with "macOS targets need a macOS host" instead of a missing-header error. The macOS binaries still link only `libSystem`.
- **Lua (10).** PUC Lua 5.5.1 (MIT) is vendored in `vendor/lua/` (library sources only, no `lua.c`/`luac.c`; the tarball's SHA-256 is in its README) and compiled into a static library, with `LUA_USE_POSIX` on Linux and macOS and never `LUA_USE_DLOPEN`. Zig never calls the Lua API: one C shim (`src/config/lua_shim.c`) runs a chunk inside `lua_pcall` and walks the returned value into a Zig tree, so a Lua error can't `longjmp` past a Zig frame. It adds 450,352 bytes (macOS aarch64, ReleaseSafe: 2,220,056 → 2,670,408). LuaJIT was left out: config needs no speed, and PUC Lua is plain C99 that Zig compiles for every target; calling the Lua API directly from Zig, or a binding such as ziglua, is left to the scripting item ([27](roadmap/27-lua-scripting-api.md)), which needs many Zig functions callable from Lua.

**Roadmap.** [01-scaffold](roadmap/01-scaffold.md) (mise, build); [09-audio](roadmap/09-audio.md) (miniaudio); [10-config](roadmap/10-config.md) (Lua); [15-gamepad](roadmap/15-gamepad.md) (SDL3).

---

## D2: Targets — six OS/architecture pairs

**Decision.** Build for linux, macos and windows, each on x86_64 and aarch64.
- **Linux** links dynamically against a baseline glibc (`-target x86_64-linux-gnu.2.28`, `aarch64-linux-gnu.2.28`), because a fully static musl binary cannot `dlopen` the glibc-built cores.
- **Windows** sets the minimum OS version to `win10_rs4` (1803, e.g. `x86_64-windows.win10_rs4`). Zig's std enables AF_UNIX sockets only at that minimum (needed by D6).
- **windows-aarch64 is tier-2.** The buildbot publishes no cores for it. It is built and released, but cores must be supplied by local path (D4).

**Rationale.** These six cover nearly every desktop user. glibc 2.28 (2018) runs on every mainstream distribution that is still supported.

**Alternatives rejected.**
- *Static musl:* cannot load glibc `.so` cores, and those are the only ones the buildbot ships.
- *Dropping windows-aarch64:* the binary costs nothing to build, and users with their own cores can still use it.

**Risks / open questions.**
- Tests run only on targets with native CI runners. The others are cross-compiled but never executed in CI.

**Roadmap.** [01-scaffold](roadmap/01-scaffold.md), [07-core-acquisition](roadmap/07-core-acquisition.md) (windows-aarch64 message), [16-release-pipeline](roadmap/16-release-pipeline.md).

---

## D3: Cores — runtime-loaded, software framebuffer only

**Decision.** Load cores at runtime with `dlopen` / `LoadLibrary` (a small in-repo wrapper, `src/libretro/DynLib.zig`: Zig 0.17.1's `std.DynLib` has no Windows backend and drops `dlerror()`) and drive them through the libretro C API. Support only software framebuffers in 0RGB1555, RGB565 and XRGB8888. OpenGL/Vulkan hardware-rendered cores are out of scope.

**Rationale.** The libretro API gives access to dozens of emulators through one interface. A terminal can only show CPU-side pixels anyway, so hardware rendering would mean an offscreen GPU context plus readback, with a large dependency cost.

**Alternatives rejected.**
- *Linking cores statically:* GPL contamination (see D4), and a huge binary.
- *Embedding specific emulators directly:* loses libretro's reach.
- *Hardware rendering via readback:* needs GL/Vulkan loaders and a GPU on headless hosts.

**Risks / open questions.**
- Cores that keep global state cannot run twice in one process. Mitigation: one process per instance (D5).
- Which environment callbacks to implement: start minimal, and add more as each real core needs them.
- Debug builds make Zig's stack unwinder forget the loaded libraries after each `dlclose` (`src/libretro/zig_unwinder_0_17_1.zig`, 10, which stops compiling on any other Zig version so that it is looked at again). Zig 0.17.1's unwinder (ELF), which Debug allocators run on every allocation, caches each library's address range and never notices an unload: a core loaded again where an unloaded one was crashed it, and its segfault handler then deadlocked. Keeping cores mapped (`RTLD_NODELETE`) was rejected: a core file replaced on disk and opened again then hit the stale mapping (SIGBUS).
- **Observed 2026-11-24** (`temui run --headless`, 600 frames, `--verbose`; both cores render correctly with the host from [03](roadmap/03-libretro-host-and-test-core.md)):
  - *snes9x 1.63* handled: `SET_VARIABLES`, `GET_VARIABLE`, `GET_VARIABLE_UPDATE` (every frame), `GET_CORE_OPTIONS_VERSION`, `SET_PIXEL_FORMAT` (RGB565), `SET_GEOMETRY`, `SET_INPUT_DESCRIPTORS`, `GET_LOG_INTERFACE`, `GET_SYSTEM_DIRECTORY`, `GET_SAVE_DIRECTORY`. Unsupported, no visible effect: `GET_AUDIO_VIDEO_ENABLE` (every frame), `GET_VFS_INTERFACE`, `GET_INPUT_BITMASKS`, `SET_SUBSYSTEM_INFO`, `SET_CONTROLLER_INFO`, `SET_PERFORMANCE_LEVEL`, `SET_SUPPORT_ACHIEVEMENTS`.
  - *Gambatte v0.5.0* handled: `SET_VARIABLES`, `GET_VARIABLE`, `GET_VARIABLE_UPDATE`, `GET_CORE_OPTIONS_VERSION`, `SET_PIXEL_FORMAT` (RGB565), `SET_INPUT_DESCRIPTORS`, `GET_LOG_INTERFACE`, `GET_SYSTEM_DIRECTORY`, `GET_CAN_DUPE`. Unsupported, no visible effect: `GET_VFS_INTERFACE`, `GET_INPUT_BITMASKS`, `GET_RUMBLE_INTERFACE`, `GET_LANGUAGE`, `GET_MESSAGE_INTERFACE_VERSION`, `SET_VARIABLE`, `SET_MEMORY_MAPS`, `SET_FASTFORWARDING_OVERRIDE`, `SET_CORE_OPTIONS_UPDATE_DISPLAY_CALLBACK`, `SET_PERFORMANCE_LEVEL`, `SET_SUPPORT_ACHIEVEMENTS`.
  - Likely next: `GET_INPUT_BITMASKS` (both ask; saves 16 `input_state` calls per frame) and `GET_AUDIO_VIDEO_ENABLE` (snes9x asks every frame; useful for run-ahead or skipping video in fast-forward).

**Roadmap.** [03-libretro-host-and-test-core](roadmap/03-libretro-host-and-test-core.md).

---

## D4: Core acquisition — nightly buildbot, pinned on first download

**Decision.** Download cores from the libretro buildbot **nightly** channel (`https://buildbot.libretro.com/nightly/{platform}/latest/{core}_libretro.{so,dylib,dll}.zip`) and extract them with `std.zip`. A core is **pinned** on first download: its hash is recorded then, and the installed core changes only through an explicit `temui core update`. The user can always override with a local path. On platforms with no buildbot cores (windows-aarch64), download fails with a message pointing to the local-path option.

**Implemented in 07** (`temui core install|update|list|remove`):
- **Storage:** the per-user **data** directory, not the cache, because a pinned core is user state that must not be cleaned away: `$XDG_DATA_HOME/temui/cores` (default `~/.local/share/temui/cores`), `~/Library/Application Support/temui/cores`, `%LOCALAPPDATA%\temui\cores`. Every file is written to an exclusively created temporary name and renamed into place; leftovers older than 1 h are swept by `install` and `update`.
- **Pin record:** `<core>.json` beside the library, with a format `version` (1), the core, source URL, download time, upstream build time (from the `.sig`, else the zip's `Last-Modified`, else absent), the SHA-256 of the extracted library, the verification (`signed` with the key id, or `unsigned`), and the core's `library_name` and `library_version`. A record that doesn't parse is reported as broken and never silently rewritten; only `update` and `remove` touch it.
- **Signatures** where the buildbot signs: linux-x86_64, linux-aarch64 and windows-x86_64 publish `{core}_libretro.{ext}.sig` (`RACSIG01`: key id, build time, the SHA-256 of the extracted library, its file name, and a P-256 ECDSA signature over the rest, reimplemented from the format's description). Both libretro public keys are built in, key 1 `d28989b6af403a92` (current) and key 2 `2e4da262818f7488` (standby), so a rotation keeps working. A `.sig` that is present but fails (malformed, unknown key, wrong name, hash mismatch, bad signature) is always fatal. A missing `.sig` (404) is fatal unless `--allow-unsigned`, which records the core as `unsigned`.
- **macOS: trust on first download.** apple/osx publishes no `.sig` files, so the core is pinned by hash only, recorded `unsigned`, and install says so.
- **Post-install check:** after the signature check, the library is opened and `retro_api_version` / `retro_get_system_info` are called (never `retro_init`), which also catches a validly signed library for the wrong platform, since the `.sig` doesn't cover the platform.
- **No downgrades:** `update` refuses a signed build older than the pinned build time unless `--allow-downgrade`. A pin without a build time skips the check.
- **Lookup:** `play` and `run` take `--core <name|path>`. A path is loaded as is (the local-path override, no pin check). A core or system name resolves to an installed core (a system's default, else its first installed alternative), and with no `--core` the ROM's extension picks the system. An installed core's SHA-256 is checked against the pin on every load; a mismatch refuses to load and names `temui core update`. `play` and `run` never download.
- **Install on launch (08):** when bare `temui` launches a ROM whose core isn't installed (`--core <name>`, or the system's default), a box asks first ("Install <core> from the libretro buildbot?"; on macOS it adds that the download is unsigned). Enter runs 07's install for that one core, with the same signature check, post-install probe and pin, on a worker thread: a box shows the bytes downloaded, the TUI stays responsive, and Esc cancels at the next check (between reads, or when a connect attempt ends), leaving nothing installed. `--allow-unsigned` isn't offered in the TUI, so an unsigned build on a signed platform fails as in 07. On windows-aarch64 the box shows the local-path message and offers no install. `play` and `run` still never download.
- **Base URL:** the config key `cores.buildbot_url` (also `--cores.buildbot_url`, 10) replaces it, and `TEMUI_BUILDBOT_URL` overrides both; a bad `TEMUI_BUILDBOT_URL` is an error, never a fallback to the config's. Only `https://` is accepted, plus `http://` to the literal `127.0.0.1` or `[::1]` for tests; signature checks apply whatever the URL. temui follows redirects itself (at most 3, never HTTPS→HTTP or off loopback). Proxies come from `https_proxy`/`HTTPS_PROXY`/`all_proxy`; `NO_PROXY` is not honored.
- **Limits:** 256 MiB per download and per extracted entry, counted while streaming; a 15 s connect timeout and a 30 s stall timeout. Only the exactly named entry is extracted, and archive paths are never used.
- **Release builds use `ReleaseSafe`, never `ReleaseFast`**, because the zip and inflate code parses untrusted bytes before the signature is checked (and, on macOS, with no signature at all). This binds 16.

A built-in system→core map covers the first systems:

| System | Default core | Alternative |
|---|---|---|
| SNES | snes9x | — |
| NES | fceumm | nestopia |
| GB / GBC | gambatte | sameboy (not on linux-aarch64) |

Cores are never bundled with temui.

**Rationale.** Never bundling cores keeps the MIT binary free of GPL obligations (most cores are GPL). Nightly is the only channel with a separate download per core: each is a deflate zip, which Zig's std can extract. Nightly files are rebuilt daily, so pinning keeps a working setup from changing underneath the user.

**Alternatives rejected.**
- *Stable channel:* ships only one `RetroArch_cores.7z` bundle of every core per platform. It has no macOS or arm64 builds, and Zig has no 7z decoder (verified).
- *Bundling cores:* GPL obligations and binary size.
- *Re-downloading the latest nightly on every launch:* not reproducible, and slow.

**Risks / open questions.**
- ~~Each nightly core has a `.sig` file; verify it if the key and format can be found.~~ **Resolved in 07:** the format and both keys come from RetroArch (`core_signature.h`, `core_signing_keys.h`; data only, no GPL code linked). A real `snes9x_libretro.so.sig` verifies against key 1 and is a committed test vector. Signed on linux-x86_64, linux-aarch64 and windows-x86_64; not on macOS.
- ~~Zig std TLS loading the system certificates on Linux and Windows.~~ **Resolved in 07:** `network.yml` ([run, 2026-11-29](https://github.com/jnschurig/temui/actions/runs/46346380204)) installed snes9x from the real buildbot on all five platforms that have cores: signed (key `d28989b6…`) on linux-x86_64, linux-aarch64 and windows-x86_64, and unsigned on both macOS runners. windows-aarch64 printed the local-path message. A certificate store that fails to load fails the request; there is no fallback to unverified TLS. The workflow runs weekly and on changes to the core-acquisition sources.
- **Accepted risk:** on macOS, Zig std TLS is the only protection for the first download, so a TLS flaw or a hostile proxy the system trusts means running attacker code. Later downloads are pinned by hash. Certificate pinning was rejected as too brittle (the buildbot's certificate rotates outside our control).
- The buildbot's layout or availability could change. Mitigation: the local-path override, `cores.buildbot_url` and `TEMUI_BUILDBOT_URL`.

**Roadmap.** [07-core-acquisition](roadmap/07-core-acquisition.md).

---

## D5: Process model — every game is a session, one OS process each, no daemon

**Decision (revised in 13).** Every game runs in a background process of its own, a **session**. The terminal is always a **client** that shows one session: it draws the picture, plays the sound and reads the keys. Until 13, `play` and the browser ran the game in the terminal's process.
- `temui play <rom>` and the ROM browser start a session and attach to it.
- `temui run --headless`: a session without a client, in the foreground or, with `--detach`, in the background.
- `temui attach <session>`: a client for a session that is already running.
- `temui ls`, `temui ctl`: scripts and tools, over the same protocol (D6).

**Sessions and clients (13).**
- **A session outlives its client and terminal,** and inherits none of the terminal's file descriptors. A core that crashes ends only its session; the client restores the terminal and names the log.
- **No in-process fallback:** if a session can't be started or reached, temui says why, and exits 1 (`play`) or stays where it was with a notice (`temui`).
- **Playable or watch-only,** fixed at the start and shown in the metadata, `info` and `ls`. `play`, the browser and `run --headless --playable` start playable sessions. Any other `run` is watch-only: clients can show, pause, speed up and end it, but it refuses their input, so a person can't disturb a scripted run.
- **Who owns what:** the session owns the mode (D15), pauses, held buttons, which client has the sound (D10) and every save file (D11). The client owns the key handling, renderer, volume, controls and panels.
- **The session decides when it ends.** A client says that it leaves, and whether for good; the session ends if that was its last client. A connection that drops without a word only detaches, so a crashed client never costs a game.
- **A stuck core:** a session that is told to end by a signal ends after 1 s if it is inside the core, and otherwise after 10 s, so that a slow save isn't cut off. If the session doesn't answer its last client's leaving within 2 s, the client sends that signal, once it has checked that the id's lock is still held. Windows has no such signal: there the client waits 10 s and then terminates the process. A client that can't wait, because its window was closed or the player pressed Ctrl-C again, sends the signal without waiting out the 2 s; on Windows it leaves the session to itself. With other clients attached, an unanswered session is never stopped, except by a confirmed `q` `x`.
- **Logs:** each process has its own. With `--log-file F`, the session logs to `F.session`.

**Multiplexing belongs to the terminal (2026-12-23).** temui shows one instance per terminal pane and has no splits, grid or layouts of its own. In Rex, a plugin ([30](roadmap/30-rex-plugin.md)) manages sessions in Rex's panes, through the `temui` CLI. Elsewhere, `temui attach` runs in the terminal's own splits, and the session list (14) switches between sessions in one pane.

Every instance is a separate OS process. Instances register themselves in a per-user runtime directory, so there is no central daemon. The directory is created with mode `0700` and sockets with `0600`, so only the owning user can connect.

**Registry (12).** Every session registers and serves a socket, except a `run --headless --no-server`, which can't be `--playable`.
- **Runtime directory:** `$XDG_RUNTIME_DIR/temui` on Linux and `$TMPDIR/temui` on macOS, when the variable is set and absolute, else `/tmp/temui-<uid>`; `%LOCALAPPDATA%\temui\run` on Windows. `TEMUI_RUNTIME_DIR` (absolute) overrides it; every test uses its own. On POSIX, a directory that isn't the user's own, or that others can enter, is refused. A socket path too long for `sun_path` (104 bytes on macOS, 108 elsewhere) falls back to `/tmp/temui-<uid>` on POSIX; under `TEMUI_RUNTIME_DIR` it is an error.
- **Ids:** six random lowercase base32 characters, plus an optional `--name`, unique among live instances (a taken one is an error). Commands take an id, a unique id prefix, a name or a pid.
- **Entry:** `<id>.lock`, `<id>.sock`, `<id>.json` (written once the socket listens; it doesn't change while the session runs, except for `ending`, set when the session starts its last saves, 13) and `<id>.frame` (D6).
- **Liveness is a file lock,** not a connection or a pid check. An instance holds `<id>.lock` locked for as long as it lives, and the OS releases it however the process ends. So a reused pid can't keep a dead entry listed, and checking takes none of the instance's client slots. `ls`, `ctl` and every instance start remove the files of entries whose lock is free; claims and sweeps take turns under `registry.lock`.
- **`spawn` and `list` are done by the client** (`src/control/client.zig`, shared by `ctl`, the sync menu, the session browser and later the palette): spawning runs `temui run --detach`, listing reads the directory and asks each instance for `info`.
- **`--detach` re-launches temui** on every OS, rather than forking a process that has threads. The parent returns once the child listens, printing its id, or with the child's error (exit 1).
- **A server that can't start** is a warning for a foreground `run` that isn't playable, which goes on without one. For every other session it is an error, since nothing could ever reach it.

**Rationale.** Process isolation keeps cores with global state from interfering with each other, and a crashing core doesn't take down the viewer. Self-registration avoids the lifecycle problems of a daemon (who starts it, what happens when it dies). Everyday play stays a single command. One way to run a game means that detaching, attaching and several clients work for every game, and that there is one play loop to maintain rather than one in-process and one over the protocol. Terminals and multiplexers already do splits, focus and layout well, and one instance per pane lets each use the terminal's graphics directly.

**Alternatives rejected.**
- *Central daemon:* extra lifecycle, and a single point of failure.
- *Multiple instances in one process:* unsafe because of core globals.
- *Engine and viewer in one process for `play` (05 to 13):* chosen at first to avoid needless IPC in the common case. But a game started that way could never be detached, and every feature of the play loop would have been needed twice. The price of the IPC is the delay from key to picture, which D8 limits.
- *Falling back to an in-process game when a session can't start (13):* keeps the second play loop alive for a case that should be fixed instead.
- *A grid and splits inside temui (planned for 14 until 2026-12-23):* a second multiplexer to build and maintain. The cost of leaving it out: no built-in view of many instances in a terminal without splits.
- *Checking liveness by connecting or by pid (12):* a connection takes a client slot and waits on a busy instance, and pids are reused.

**Risks / open questions.**
- ~~Runtime directory location per OS, and Unix socket path length limits.~~ **Closed in 12:** see the registry above.
- Rex's plugin API is new and experimental (2026-12), so 30 rechecks it before starting. Only the plugin depends on it.
- On Windows the runtime directory's privacy rests on the user profile's ACL; temui doesn't check it.

**Roadmap.** [05-play-loop](roadmap/05-play-loop.md), [12-control-protocol-and-registry](roadmap/12-control-protocol-and-registry.md), [13-attach-detach-viewer](roadmap/13-attach-detach-viewer.md), [14-sessions-and-command-palette](roadmap/14-sessions-and-command-palette.md), [30-rex-plugin](roadmap/30-rex-plugin.md).

---

## D6: Control protocol — versioned NDJSON over a local Unix socket

**Decision.** Versioned, line-delimited JSON over a local AF_UNIX socket, with one code path on every OS (Windows 10 1803+ supports AF_UNIX). Commands:

- spawn, list (both done by the client, D5), attach / detach, kill
- join / leave, set mode, hold buttons, open or close a panel, listen to the sound (13: what a player's client needs)
- pause / resume / step N, set speed, reset
- set input, save / load / list / delete states, export / import SRAM
- list memory spaces, read / write RAM (one place, or several at once), grab frame
- set viewer frame rate

Frame pixels travel over shared memory when the client is local. Inputs sent over the socket take effect on a specific frame number, so a given sequence of steps and inputs always replays to the same result (assuming the core itself is deterministic). The TUI command palette and `temui ctl` send the same commands, so a person in the TUI and an outside agent or script have the same power. For example, either can spawn an instance and see it appear in the other's view.

**Protocol v1 (12)** is specified in [protocol.md](protocol.md); a test checks that it covers every command, event and error code. The choices behind it:
- **Compatibility:** `protocol` is one integer, and an instance speaks exactly one version; `hello` with another is refused. Within a version, changes are additive only. Clients ignore reply fields and events they don't know, while instances reject unknown request fields and commands, so a typo or a feature an older instance lacks is an error rather than silently ignored.
- **Frames** go through a shared-memory file, `<id>.frame`, in the runtime directory: a regular file mapped by both sides (`mmap`, a section on Windows), not `shm_open`, so it has the directory's permissions and is swept with the entry. It has two slots with sequence numbers, by which a reader detects a frame overwritten while it was copying. `inline` (base64 in the reply) is the fallback.
- **Clients and scripts (13).** `join` makes a connection a **client**. Only clients count for leaving, the mode, the sound and automatic saving (D11); a script that merely takes frames with `attach` affects none of these. Up to 16 connections, clients or not, can use one session.
  - Clients get `status` events (mode, pause and its cause, speed, fps, number of clients, sound, saving, notices), on every change and with statistics at most 4 times a second, and `audio` events if they listen (D10). Other connections never see either.
  - `leave` is answered at once with whether the session ends; then it saves, sends `exit` and closes. A dropped connection counts as leaving without ending.
  - The new abilities are new commands rather than new fields on old ones, because an instance rejects unknown fields and `hello` lists only commands. A client that misses one of them in `hello` only watches.
  - `ctl` offers what a person can do in a client: states, reset, and SRAM export and import.
- **Viewers never slow an instance.** Each has its own rate, up to 240 fps, and gets the newest frame, never a queue. A frame is copied only for a `grab_frame` or a due event. All socket I/O is non-blocking, and a client that lets 8 MiB of output pile up is disconnected.
- **Input** is combined per button with OR: a button is down while any client (`hold`) or a script (`set_input`) holds it, so an agent can drive a game that a person is watching, and two people can share one. A client's buttons are released when it leaves, however it does. `set_input` stays tied to frame numbers; `hold` applies from the next frame run.
- **Memory** is addressed by libretro region (`save_ram`, `rtc`, `system_ram`, `video_ram`) and offset, and since [29](roadmap/29-memory-bus-addressing.md) also by:
  - `bus`, the console's CPU bus addresses, as RAM maps write them. They are translated through the memory map the core sends, used alone, or else through a built-in layout over the regions (SNES, NES, GB, GBC). snes9x sends no map, so the SNES always uses the layout. No code is specific to a core or a system: a new system adds data, or nothing if its core sends a good map. Bank switches aren't followed, because cores send their map once.
  - `rom`, the ROM file as loaded, read-only, for tools that identify a game or look up its tables.
  - `batch_ram` compares, reads and writes several places between the same two frames, so a client that decides and then writes can't be overtaken by a frame.

  - `watch_ram` sends chosen places, in any space, after every frame, so that a tool sees each frame's values without asking for them. The game never waits for a watcher: beyond 1 MiB of waiting events, further ones are dropped, and the next event says how many. A client that must not miss any uses `step`. It samples from a hook in `Engine` that runs once after every emulated frame and knows nothing of the protocol, for Lua (27) to use too.

  All spaces are served by one module, `src/memory/Memory.zig`, which knows nothing of the protocol, so that Lua (27) can use it too. The translation is written from `libretro.h`; nothing is vendored.
- **`kill`** is refused while another client watches, unless it says `force`. Scripts that own an instance send `force`, so a person watching can't block them. The refusal names how many others there are, and a person's client then asks (D15).
- **A covered game** (one on which a client has a panel open: a browser, the controls screen or the state explorer) still answers, but refuses `step` and `resume`.

**Performance (12).** Many instances side by side is the point, so control must cost almost nothing unused and little when used. The bench (`zig build bench-control`) reports and never fails (D14). Measured on an M2 Max with the test core ([results](bench/12-control.md)):

| Target | Result |
|---|---|
| A server without clients costs at most 1 % | 0.12 %, within the noise |
| One 60 fps viewer costs at most 5 % | 0.14 %, within the noise |
| A paused instance uses under 0.1 % CPU | 0.0000 % |

Reads by `bus` address cost 4 to 10 ns each, plus the copy. A `watch_ram` of 16 small places at 60 fps costs 0.02 % of a CPU core, against a target of 1 % ([results](bench/29-memory.md)).

Eight unthrottled instances together ran at 96 % of eight times one alone. An unthrottled run looks at its sockets at most once per ms, and without `poll`: on macOS even a zero-timeout `poll` gives up the CPU for about 10 µs, which cost 2.25 %.

**Rationale.** NDJSON can be debugged with `socat` and `jq`, and any language can speak it without a code generator. Unix sockets carry filesystem permissions (D5). Frame-numbered inputs are what RL and test harnesses need to be reproducible.

**Alternatives rejected.**
- *TCP:* network exposure and auth to design. Control is local-only.
- *gRPC / protobuf:* code generation and a large dependency.
- *MessagePack:* not readable for debugging. Bulk data (frames) already bypasses JSON via shared memory.
- *Windows named pipes:* a second code path, and not needed: AF_UNIX works on Windows (12).

**Risks / open questions.**
- AF_UNIX on Windows at runtime: **retired in 12**. `src/control/sock.zig` passes its tests on the windows-x86_64 and windows-aarch64 CI runners ([run](https://github.com/jnschurig/temui/actions/runs/50953331847)), so named pipes aren't needed. It uses Winsock directly, not Zig std's AFD sockets: the play loop has one wait, and `WSAEventSelect` gives it a single event for the listener and every client, which std's handles don't offer.
- ~~Cross-platform shared-memory API and its lifetime.~~ **Closed in 12:** a mapped file, through Zig std's `Io.File.MemoryMap`; its tests pass on all six CI runners, a reader that outlives the instance included.
- ~~Protocol versioning and compatibility policy.~~ **Closed in 12:** see above.
- The bench hasn't been run on Linux or Windows, nor with a real core.

**Roadmap.** [12-control-protocol-and-registry](roadmap/12-control-protocol-and-registry.md); used by 13, 14, [18-python-client](roadmap/18-python-client.md), [19-libtemui-embed](roadmap/19-libtemui-embed.md), [22-multi-instance-input-broadcast](roadmap/22-multi-instance-input-broadcast.md).

---

## D7: Rendering — one renderer interface, three backends, auto-selected

**Decision.** One renderer interface. The backend is chosen automatically by querying the terminal and can be overridden with a flag.

- **Kitty graphics** (primary): sends frames at native resolution and lets the terminal scale them. Each instance alternates two image ids: it transmits and places frame N on one id, then deletes the other id's placement. Re-sending a single id flickers severely in Ghostty (a photosensitivity hazard), and alternating costs nothing measurable (02). The transport order is a per-terminal preference, keyed by XTVERSION. The default order is shared memory when local, then temp file, then inline zlib. In Rex the order is inline zlib first, because its shm and file paths cost about 2× the terminal CPU (02). Inline zlib is always in the chain (last by default, first in Rex) and is the only remote option. Raw inline RGB/RGBA is not used. Supported in kitty, Ghostty, WezTerm and Rex.
- **Half-block truecolor** (universal fallback): `▀` with foreground/background colors, two pixels per cell; only changed cells are redrawn.
- **ASCII**: a brightness ramp with optional color. Resolution is the terminal's size in character cells (font size doesn't matter). Meant to be cheap when many instances are visible.

Sixel and iTerm2 protocols are deferred, so Windows Terminal gets half-block or ASCII at first.

**Rationale.** Kitty graphics gives full resolution at the lowest CPU cost wherever it's supported. Measured in [spike 02](spikes/02-terminal-graphics.md) on an M2 Max at 256×224 and 60 fps, the total CPU per frame for temui plus the terminal was 3.7 ms for Ghostty with shm and 5.9 ms for Rex with zlib. Half-block works on any truecolor terminal. ASCII keeps many instances side by side affordable.

**Alternatives rejected.**
- *Sixel first:* palette-limited, and encoding is CPU-heavy at 60 fps. Deferred to 17.
- *Scaling in temui:* wastes bandwidth when the terminal can scale. Under review in [24](roadmap/24-crisp-scaling.md): terminals scale with linear filtering, which blurs large windows.
- *Kitty Unicode placeholders:* unnecessary for full-pane rendering.
- *One global transport order* (rejected after 02): the cheapest transport differs by terminal (Ghostty shm, Rex inline zlib).
- *One image id per instance* (rejected after 02): flickers in Ghostty.

**Risks / open questions.**
- Throughput at 60 fps: measured in 02. Ghostty 1.4.0 and Rex 0.1.0-preview.19 pass 60 fps with every transport, and unpaced every kitty transport reaches 500 fps or more. Rex's reported slow frame rates did not reproduce, so half-block is not Rex's default. kitty, WezTerm, SSH and tmux are not measured; they use the default order until measured. Re-measured through the production renderer in 04 ([results](bench/04-renderers.md)): Ghostty with shm and Rex with zlib hold 60 fps with a p99 frame interval of about 20.5 ms, and temui's own cost is 0.3 and 0.6 ms per frame. Half-block also holds a paced 60 fps, but costs about 10 ms per frame for temui plus the terminal when every cell changes, about 3.5× kitty graphics.
- Detection: some terminals answer the kitty query but perform poorly. Allow a per-terminal override in config.
- tmux needs passthrough for kitty graphics (best-effort; half-block works).
- Boxes over a kitty image (05, extended in 06): each placement carries a z-index, keyed by XTVERSION like the transport order. The default is `-1073741825`, which puts the image below cells with a non-default background, so a box whose every cell has a non-default background (the leader menu and the centered boxes since 06, the stats overlay in 05) draws solidly on top. Half-block and ASCII keep clear of up to four rects at once, and repaint each one's cells when it closes. Verified in Ghostty 1.4.0 and Rex ([results](bench/05-play-loop.md)). A terminal that ignores the negative z gets `-1` as its per-terminal value; none needs it yet.

**Roadmap.** [02-spike-terminal-graphics](roadmap/02-spike-terminal-graphics.md), [04-renderers](roadmap/04-renderers.md), [17-sixel-renderer](roadmap/17-sixel-renderer.md), [24-crisp-scaling](roadmap/24-crisp-scaling.md).

---

## D8: Timing and speed — decoupled emulation and presentation

**Decision.**
- **Pacing (revised in 13):** a high-resolution wall-clock timer paces every session, with or without sound. The client that plays the sound corrects for the difference between the session's clock and its device's, by resampling at a slightly different rate (at most ±0.5 %, too little to hear). The picture never waits for the sound.
- **Speed controls:** fast-forward at N× or unthrottled; slow motion, pause and single-step.
- **Headless runs are unthrottled by default (12),** with or without `--frames`; `--speed` sets another speed, and any client can change it. One that nobody stops keeps a CPU core busy, which `--help` says, pointing to `--speed 1`.
- **Presentation:** decoupled from emulation. Frameskip means presenting fewer frames than are emulated, and each viewer sets its own presentation rate (e.g. 60 fps, 1 fps, or one frame per 5 s).
- **Every frame at once (13):** a frame is announced as soon as it has run, and drawn when it arrives. A rate timer is used only for a client whose rate is below the game's; rates within 1 % of the game's current rate, speed included, count as equal, so 60 on a 60.1 fps game shows every frame. The default rate is the one the core reports, and `video.present_fps` sets it for all systems or per system (D9's names).
- **Delay (13):** from a key press to the drawn frame, a client's median is at most 2 ms above the in-process `play` it replaces, and sound adds nothing measurable. *Open until measured at the end of 13;* the baseline is 10.17 ms without sound and 17.03 ms with it ([results](bench/13-sessions.md)).

**Rationale.** The sound device belongs to the client (D10), and clients come and go, so the session can't follow a device's clock: it needs a pace of its own that no client changes. Correcting the rate in the client keeps the two clocks from drifting apart, which would make the sound crackle or lag. Terminals cannot keep up with every emulated frame at high speed, so presentation has to be independent.

**Alternatives rejected.**
- *Vsync:* a terminal has no vsync.
- *Always wall-clock, without correction:* audio buffer underruns and overruns cause crackle.
- *Pacing on the audio buffer (09 to 13):* simple and free of drift while the game and the device shared a process, and the reason dynamic rate control was rejected then. Across processes the game would wait for a client. It also cost about 7 ms of delay, because a finished frame waited for a separate drawing timer.

**Risks / open questions.**
- Timer precision on Windows (default 15.6 ms tick). **Implemented in 05:** the wait uses a high-resolution waitable timer (`CreateWaitableTimerExW` with `CREATE_WAITABLE_TIMER_HIGH_RESOLUTION`), and a unit test on the Windows CI runners checks that it wakes within tolerance. Not yet measured in a real Windows console.
- The wall-clock pacer (05) keeps an absolute schedule, so jitter doesn't accumulate: 18000 frames in 300.0 s in Ghostty and Rex ([results](bench/05-play-loop.md)). When it falls more than 100 ms behind (a stall, a slow present), it re-bases to now instead of bursting to catch up. Under unthrottled speed, emulation gets at least the last present's cost per loop, so slow presents don't starve it.
- **Audio pacing (09), replaced in 13** by the wall clock and the client's rate correction: the engine paces on audio only when an output is open and hasn't failed, the game is running, and the speed is exactly 1×. Otherwise (paused, stepping, any other speed, `--no-audio`, no device, a failed device) the wall-clock pacer runs. Audio pacing runs a frame while less than **64 ms** is buffered (measured at the device rate, from the ring's cut point) and otherwise waits until the buffer will drop below it, at least 1 ms ahead. It counts the samples the core actually produces, so emulation follows the device's clock; there is no dynamic rate control. Entering audio pacing refills the empty buffer first (about 4 frames back to back) and then fades in; leaving it fades out, discards what is buffered and re-bases the wall-clock schedule at now, so there is neither a burst nor a stall. A core that produces no samples for 8 frames in a row is paced on the wall clock until it does, so a silent core can't run unthrottled. Measured over 600 s at 1×: 59.98 fps (0.03 % under the test core's 60), the buffer between 66 and 80 ms, 0 underruns ([results](bench/09-audio.md)).

**Roadmap.** [05-play-loop](roadmap/05-play-loop.md), [09-audio](roadmap/09-audio.md), [13-attach-detach-viewer](roadmap/13-attach-detach-viewer.md).

---

## D9: Input — kitty keyboard protocol, Windows console input, SDL3 gamepads

**Decision.**
- **Keyboard:** the kitty keyboard protocol (press/repeat/release events) where the terminal supports it, and the console input API on Windows. **Game input needs release events:** where the terminal doesn't report them, game input is disabled and the rest of the UI still works (revised in 06; the first design guessed releases).
- **Gamepads:** through SDL3 (gamepad subsystem only, statically linked), mapped to the libretro RetroPad.
- **Bindings** are configurable.
- **Sources:** input comes from any number of clients and from scripts, all over the control socket, combined per button (D6). A client reads the keys and the player's `controls.lua`, and sends RetroPad buttons, so a session knows nothing of keys. It sends them as soon as a key is read, only in game mode, and only to a playable session (D5).

**Implemented in 06.** All three paths decode into one key model (key, modifiers, press/repeat/release). The kitty protocol is pushed with flags 15 (disambiguate, event types, alternate keys, all keys as escapes) on the alternate screen, and popped by the session's pre-built restore string, so a crash pops it too. Windows reads `KEY_EVENT` records with `ENABLE_VIRTUAL_TERMINAL_INPUT` cleared. Focus loss releases every button on every path.

- **Game input disabled** (no release events: tmux, Terminal.app, a detection timeout): `play` starts in TUI mode with a red `GAME MODE DISABLED` flag in the status line. Pause, speed, stats, the menu and quitting all work. TUI keys are decoded from legacy bytes.
- **Recheck before game mode:** with game input disabled, `i`, Enter and the mode key ask the terminal again: temui pushes flags 15 (or, once pushed, sets them with `CSI = 15 ; 1 u`, so the stack never grows), then sends `CSI ? u` and DA1. Nonzero flags enable game input and enter game mode; zero flags, DA1 alone, or no answer within 2 s show a 3-s notice naming the terminals that work and `--keyboard kitty`. Flags pushed this way are popped on exit too.
- **Input lost:** with flag 8 a kitty-protocol terminal never sends a key as a plain byte, but one arriving doesn't prove the protocol is gone: the tail of a sequence split across slow reads looks the same. So temui drops it and asks the terminal (`CSI ? u` and a DA1 sentinel); keys in legacy form are dropped until the answer. Flags still set: nothing changes. Zero flags, DA1 alone, or no answer within 2 s: temui releases every button, pauses and shows a modal box, and game input stays disabled until a recheck finds the protocol, so a button can't stick for want of a release.
- **Fixed hold, for automation only** (`--keyboard legacy`): each press holds its button for 100 ms, and a repeat or resend renews it. Scripts driving a pty get usable game input; people are pointed at a terminal with the protocol. A `LEGACY` flag shows in the status line. Esc isn't the mode key there (see D15).
- **Bracketed paste** is on during play on every POSIX path and off in the restore string. A paste is discarded, so pasted text never reads as key presses (and, on the kitty path, never as plain bytes that would trip *input lost*). If no pasted byte arrives for 500 ms before the end marker, the paste is ended and logged, so a lost marker can't lock out input. On Windows a paste arrives as ordinary key events.

**Bindings implemented in 11** (`src/controls/`). 06's hardcoded table (`bindings.zig`) is gone.
- **Model:** per system (`snes`, `nes`, `gb` for GB and GBC, and `retropad` for a ROM of unknown system), a list of controllers, each a RetroPad button → at most one key; one key binds at most one button per system. Controller N is libretro port N−1. Counts (default, max): SNES 2/5, NES 2/4, GB 1/2, RetroPad 1/8. Built-in defaults are one data table: controller 1 keeps 06's layout (each system takes the buttons it has), the rest start unbound. A controller is a struct with a `keys` field, so gamepads (15) add a sibling without changing the shape.
- **N ports:** the host keeps input state for 8 ports; the engine's `set_input` carries a port; ports past a mapping's count read 0. Which port devices a core reads (snes9x's multitap) is left to the core: temui doesn't call `retro_set_controller_port_device`.
- **Matching** is unchanged: the unshifted character, Shift ignored, never with Ctrl, Alt or Super. Letters are stored lowercase. A US-shifted symbol in config is a warning (it matches only where the terminal reports that character unshifted); the binding prompt always records the unshifted key.
- **System names** (`snes`, `nes`, `gb`, `retropad`) are also the keys of `video.present_fps` when it is set per system (13, D8), such as `{ snes = 60.1, nes = 60.1 }`.
- **Bindable:** printable characters, Space, Enter, Tab, Backspace, arrows, Home/End/PgUp/PgDn/Insert/Delete, F1–F12, Left/Right Shift. Never: Esc, Ctrl-C, the leader, the mode key, the speed keys, Ctrl/Alt/Super/Caps Lock alone, chords. A leader or mode key `ctrl-h/i/j/m/[` (or `ctrl-tab/enter/backspace/esc`) also reserves the plain key it arrives as without the kitty protocol. All in `keyname.zig` (`parseGame`, `bindable`, `reservedWhy`).
- **Shift capture limits:** Left/Right Shift arrive alone only with kitty flag 8 and on the Windows console; legacy never sees them. `Modes` passes modifier-only events to the game only when they are bound.

**Rationale.** Games need held keys, which plain terminal input can't express. The kitty protocol and the Windows console API both report key releases. SDL3's gamepad database handles controller quirks.

**Alternatives rejected.**
- *Raw OS keyboard hooks (evdev, CGEventTap):* need permissions, and don't work over SSH.
- *Hand-rolled gamepad support per OS (hidraw / IOKit / XInput):* large surface; SDL3 already solves it.
- *Guessing releases from auto-repeat* (built first in 06, dropped after the manual run): a tap can't be told from a hold until the terminal's repeat delay has passed (250–800 ms; 660 ms by default on X11), so every tap held its button that long, and only one key can be held at a time, because a terminal repeats only the last key pressed. That is too imprecise for real-time play, and a warning box doesn't make it usable.

**Risks / open questions.**
- The SDL3 gamepad-only static build on all six targets. → 15.
- Over SSH, gamepads attach to the remote host (same limitation as audio).

**Roadmap.** [06-keyboard-input-and-modes](roadmap/06-keyboard-input-and-modes.md), [11-game-control-mapping](roadmap/11-game-control-mapping.md), [15-gamepad](roadmap/15-gamepad.md).

---

## D10: Audio — miniaudio, one audible client per session

**Decision.** Use miniaudio, which loads OS audio backends at runtime and so adds no link-time dependencies. Audio is resampled to the device rate. The client opens the device; a session never does (revised in 13). Of a session's clients, one plays its sound. Audio is muted at speeds other than 1× and while paused. Over SSH, audio plays on the remote host; this is a documented limitation.

**Sound through a client (13).**
- **Stream:** the session sends the core's samples, unchanged, in `audio` events after each frame's event, only at 1×, unpaused, and only while a client listens. An unwatched session copies nothing.
- **Who hears it:** the client that attached last with sound on (it is on unless `--no-audio`). The others are silent and say so. When that client leaves, the one before it gets the sound back.
- **A slow client loses sound** and never slows the game: beyond about 250 ms of waiting samples, further ones are dropped, separately from D6's output limit. After a gap or a stall the client returns to its target with a short fade.
- **Volume and mute** belong to the client.
- **Buffer:** `audio.buffer_ms` (1 to 200) is how much the client keeps buffered, `audio.period_ms` (1 to 20) the period it asks the device for; both are read at the start. temui never changes them by itself. Underruns are counted in the stats, and the exit summary points to `audio.buffer_ms` if there were any. *The defaults are open until measured at the end of 13;* until then they are 09's 64 and 10.
- **Holding the buffer (implemented in 13,** `src/client/Sound.zig`**):** the setting is the level just before a frame's samples arrive, so the buffer moves around it by about a frame up and half a period either way. The level is averaged over about 1 s, and the rate is corrected by half of the distance per second, which settles 2 ms off for clocks 0.1 % apart. The correction changes only how far the resampler advances per sample, not its filter, so it makes no step in the sound.
- **Starting over:** when samples are missing (`position`), the buffer ran empty, or the average is more than 30 ms plus the device's buffer off, the client fades out, collects a full buffer again, drops what is older, and fades in. An underrun counts once, and only if sound follows it, so pausing or ending a game isn't one.
- **No device,** or one that stops: the client gives up the sound with `listen`, so another client can have it.

**Rationale.** miniaudio is a single C file (public domain / MIT-0) that covers every target. The device belongs where the player is, and a session has to run on when the player leaves. One audible client per session avoids hearing the same game twice, slightly apart, and detached sessions are silent.

**Alternatives rejected.**
- *SDL3 audio:* would pull in more of SDL than the gamepad subsystem.
- *cubeb / PortAudio:* heavier builds.
- *Pitch-shifting audio at non-1× speeds:* unneeded complexity.
- *The session opens the device, handed over with `attach --audio` (planned until 13):* every session would need a device ready, and handing it over would interrupt the sound and the game's pace.
- *Adapting the buffer automatically (13):* the delay would change while playing, for reasons the player can't see.

**Implemented in 09** (since 13, in the client):
- **Build:** miniaudio 0.11.26 is vendored in `vendor/miniaudio/` and compiled once per target through a small C shim (`src/audio/ma_shim.c`) that exposes a narrow C ABI to Zig, so its header is never translated. Decoding, encoding, generation, the resource manager, the node graph, the engine and the null backend are compiled out. Backends are loaded at run time: the Linux binary starts and plays silently in a container with no audio libraries, and the macOS binaries link only `libSystem`.
- **Output:** the system's default device, opened when a game starts in `play` or the browser (never by `run`), as `f32` stereo at the device's native rate, asking for a 10 ms period (Core Audio granted 480 frames × 3 at 48 kHz). The core's `i16` samples are converted to `f32` and resampled to the device rate with miniaudio's linear resampler and its low-pass filter. A fractional core rate (snes9x's 32040.5 Hz) is passed as integer rates scaled by 1000, because miniaudio's float ratio is truncated to 1e-6. The samples go through a lock-free single-producer, single-consumer ring (at least 250 ms) to the device callback, which never allocates, locks or logs. Launching another ROM closes the device and opens a new one at the new core's rate. A mid-game sample-rate change (`SET_SYSTEM_AV_INFO`) is logged once and not followed.
- **Silence without pops:** the callback applies a gain that fades in and out over 5 ms (pause, other speeds, the browser, quitting) and ramps mute and volume over 10 ms. On fade-out the ring is cut at the producer's write position, so stale audio never plays later and a refill written after the cut is kept. Stepping is silent. An underrun plays silence.
- **Controls:** `--no-audio` (`play`, `attach` and bare `temui`; `run` rejects it), and the audio menu (D15). Volume starts at 100 % unmuted, in 20 % steps, and lasts for the process (persisting it is 10's).
- **Failure:** no device, or one that can't be opened, plays silently with wall-clock pacing, and the reason goes to the log and the status line (`no audio`). A device that stops without temui asking (unplugged with nothing to follow, a backend error) switches to wall-clock pacing without a stall, logged once; a lost device isn't reopened. Where the backend follows the default device itself (Core Audio), it does.
- **Observability:** the open logs the backend, device, rate, period and buffer. The per-second stats and `o`'s detailed stats show the estimated delay (since 13: what is buffered, plus the device's own buffer) and the underrun and overrun counts, and the exit summary adds an audio line.

**Risks / open questions.**
- The smallest buffer that plays without underruns, and whether rate correction holds the delay steady over 10 minutes. → measured at the end of 13.

**Roadmap.** [09-audio](roadmap/09-audio.md), [13-attach-detach-viewer](roadmap/13-attach-detach-viewer.md) (sound through a client).

---

## D11: Persistence and config — SRAM autosave, save-state slots, a Lua config, a JSON state file

**Decision.** SRAM is saved automatically, as long as the session is attached and no other one saves to the same place (13). Save states go in nine numbered slots, a quick slot and named states, and quitting a game writes a resume state that its next launch loads. Saves and states are the user's **data**, in the per-user data directory. Config and state are separate files in the platform's standard locations: the **config** is the user's (`config.lua`, which temui never writes), remaps made in the UI go in a module beside it that temui writes and the config `require`s (`controls.lua`, 11), and **state** is what temui remembers by itself (`state.json`, disposable).

**Config (10).** `config.lua` is a Lua chunk that returns a table (WezTerm style):
- **Location:** `$XDG_CONFIG_HOME/temui/config.lua` when `XDG_CONFIG_HOME` is set and absolute, else `~/.config/temui/config.lua`, on Linux and macOS (on macOS, as terminal tools there do, rather than `~/Library/Application Support`, which keeps temui's state, logs and cores); `%APPDATA%\temui\config.lua` on Windows (roaming: config follows the user). `--config <path>` reads another file (which must exist), `--no-config` reads none. A missing default file means built-in defaults.
- **Read once, at startup,** by bare `temui`, `play`, `run` and `core`, before the terminal is touched or anything is detected; the resulting config never changes while temui runs, and a change applies at the next start. Per-terminal values are tables temui matches after detection (`video.renderer`). `run` applies only `log.level`, `cores.buildbot_url` and `saves.dir` (to resolve `--state`, 25, and a `--persist` name, 12) from it (after validating the whole file), so a user's config can't change a scripted run; `run --playable` (13), which is meant for a person, applies all of `saves.*`.
- **Running it:** the standard libraries are available (a config is the user's own code, as in Neovim and WezTerm). temui reads `config.lua` and each `require`d module itself (`<config dir>/<mod>.lua` or `<mod>/init.lua`; no C modules, `package.cpath` empty) and hands Lua the bytes, so paths with non-ASCII characters or `;` work on every platform; files a config opens itself (`io.open`, `dofile`) go through C's `fopen` and may not. `print`, `io.write` and `io.stdout` go to the log, never stdout (D13). A wall-clock budget of 1 s, checked every 1000 instructions, stops a runaway config, and `pcall`, `xpcall` and coroutines can't swallow it. The check is a Lua debug hook, which doesn't run in blocking calls (`os.execute`, `io.popen`, reading stdin), finalizers or long loops inside one C function, so each chunk runs on a thread of its own: after 10 s temui stops waiting for it, reports the config as stuck and exits without C's cleanup, which could wait for a file the thread holds. Vendored Lua stays as released: a finalizer could be limited by editing `lgc.c`, but that wouldn't cover the other cases.
- **Validation** follows a declarative schema (`src/config/schema.zig`: key path, type, parser, doc line, default, flag) that also generates the flags, `--help`'s key list and `temui config init`'s template, so they can't drift. Types are strict: a wrong type or value is an error, every error is reported at once (`key.path: expected …, got …`), and temui prints them to stderr and exits 2 before touching the terminal; syntax and runtime errors show `file:line`. Unknown keys are lenient: a warning with the nearest known key (edit distance ≤ 2), in the log, `temui config check` and a transient status-line notice, so a config written for a newer temui still loads.
- **Flags:** every key with a simple value is also a flag named by its path (`--emulation.speed 2`, `--emulation.speed=2`), parsed by the same parser. Precedence: flags > config > defaults, and each resolved value is logged with its source. On the command line an unknown or table-valued key is an error, and each command accepts only the keys it uses (`play` and bare `temui`: all; `run` and `saves`: `log.level`, `cores.buildbot_url`, `saves.dir`; `core`: `log.level`, `cores.buildbot_url`; `config`: none). The older flags stay as aliases (`--speed`, `--present-fps`, `--renderer`, `--mode-key`, `--verbose` = `--log.level debug`).
- `temui config path`, `temui config check [<file>]` (exit 0 or 1) and `temui config init` (a commented template with every key at its default, and `controls.lua`'s template; amended in 11, see below).

**Controls (11).** The config's `controls.snes|nes|gb|retropad` keys (table-valued, no flags) each replace a system's mapping wholesale (D9); validation reports every error with its key path, reserved keys after flags are applied, naming the flag (`--input.leader`) when one made a key reserved.
- **`controls.lua`:** the controls screen (D15) writes its remaps to `controls.lua` beside the config in use, a pure data module returning `{ system = { { keys = { … } }, … } }` with a fixed header (temui writes it; `config.lua` loads it with `controls = require "controls"`; other comments are lost on save). `config.lua` is still never written. `require "controls"` returns `{}` while the file is missing. With no `config.lua`, the built-in config is `return { controls = require "controls" }`; `--no-config` reads neither, and remaps then last only for the session.
- **Layering:** only `play`, bare `temui` and `run` read `controls.lua` (`run` keeps nothing of it); `core` and `config path` don't. temui also runs `controls.lua` alone to learn its own value, so it is validated (errors prefixed `controls.lua: snes[2].keys.a: …`, exit 2) even when not required, and a config system equal to it isn't reported twice. A reserved key in it is a warning, not an error (`schema.shadowedInControlsLua`, after the flags): the screen refuses reserved keys, so one gets there only as a default the leader covers or through a leader changed since (a flag for one session, or `run`, which keeps the default leader), and the reserved key acts first in game mode, so the binding just does nothing. A reserved key that `config.lua` itself writes stays an error. The loader records whether `config.lua` required `controls`; startup logs each system's resolved mapping and source (`default`, `config`, `controls.lua`), a config that doesn't require it, and each system where the config overrides it, and the controls screen shows the same warnings.
- **Saving:** each change writes the systems the file had at startup plus those remapped since (`R` removes one), through a temporary file and a rename; hand-edited values survive, comments don't. A failed save keeps the change for the session and says so (box and log). Two processes saving at once: the last write wins (the rename keeps the file whole); not otherwise handled.
- **`config init`** writes `config.lua` (with `controls = require "controls"` in effect) and `controls.lua` (defaults commented out, reserved keys listed, `return {}`). Replacing 10's refusal: existing files are named and replaced after one `y` on a terminal, refused without one unless `--force`; each is first renamed to the first free `X.bak`, `X.1.bak`, …, and each backup's path printed. If the new file can't be written in full, the part that was is deleted and the backup renamed back.

**Saves and states (25).** All under the save directory: `saves.dir` (`~` expands; absolute after expansion), else the per-user **data** directory, `$XDG_DATA_HOME/temui` when set and absolute, else `~/.local/share/temui`; `~/Library/Application Support/temui`; `%APPDATA%\temui` (roaming, like the config). `<system>` is the catalog system (`snes`, `nes`, `gb`, `gbc`), found from `--core` then the extension, as controls are (D9), or `other` for a ROM temui can't place; `<rom>` is the ROM's file name without its extension.
```
saves/<system>/<rom>.srm             SRAM, raw bytes (RetroArch's format, so files copy in and out)
saves/<system>/<rom>.srm.bak         the SRAM as it was on disk when this session first wrote it
states/<system>/<rom>/slot1.state … slot9.state, quick.state, resume.state, named/<name>.state
                                     each with <file>.bak: the state it last replaced
```
- **Keys:** `saves.dir`; `saves.autosave_interval` (seconds between SRAM checks, default 10, 0–86400; 0: only on reset, unload and exit); `saves.resume` (default `true`); `input.quick_save` / `input.quick_load` (D15). Missing directories are created as needed (`saves/<system>/` when the game loads), and stale temporaries in each are swept when it is opened. An unusable directory is a warning (log and transient notice): the game runs with saving off.
- **`GET_SAVE_DIRECTORY`** returns `saves/<system>/` (for cores that write their own files), the ROM's directory when that is unusable (logged), or `--save-dir`, which still sets only this (`--saves.dir` moves temui's saves).
- **SRAM:** loaded before the first frame (a wrong-sized file up to the smaller size, with a warning). Every `autosave_interval` s temui compares it with what it last loaded or wrote and writes it only when it changed; also before a reset, before an unload (switching ROMs included) and on every graceful exit. A failed write is logged and shown, and the next interval retries. A core with no SRAM writes nothing. Killing temui loses at most one interval.
- **State files:** a little-endian header, `"TEMUISTA"`, format version (u32, 1), header length (u32: a later version can add fields an older temui skips), Unix time (i64), ROM hash (u64, XxHash3-64 of the ROM's bytes: not cryptographic, it only tells ROMs apart), payload length (u64), core name and core version (u16 length + bytes each), then the `retro_serialize` bytes. A load refuses a bad header, a truncated file, another ROM's hash or another core's name, with a notice and a log line, leaving the game untouched; another core *version* loads with a warning. Times shown in the menus come from the header, in local time, not from the file's mtime (which a copy changes).
- **Writes:** every file is written atomically (temp file, fsync, rename). An overwrite renames the old file to `.bak` before renaming the temp over it, so a crash in between leaves the state under `.bak`; `.srm.bak` is written from the bytes loaded at startup. Only what needs the core runs on the emulation loop (copying and comparing SRAM, `retro_serialize`, loads); the file writes go to one low-priority background thread (`nice` 10 on Linux, QoS *utility* on macOS, `THREAD_PRIORITY_BELOW_NORMAL` on Windows), which reports each result and its duration back to the loop for the notice and the log. A load waits for pending writes; unloading and quitting wait for them too.
- **Resume:** with `saves.resume` on, a core that can serialize and a usable directory, every graceful exit with a game loaded (Space `q`, Ctrl-C, SIGTERM, SIGHUP, Windows console close, input EOF, `--duration`) and every unload writes `resume.state`, then SRAM; an exit on an error writes SRAM only (but an error on a terminal that has hung up is a graceful exit: reads and writes can fail just before the SIGHUP comes), and the watchdog's `_exit` (D15) nothing. The next launch of that ROM (`play`, the browser, `roms.open_last`) loads SRAM, then `resume.state` ("Resumed"), then takes `--paused`'s first frame. The file stays; the next quit replaces it (the old one as `.bak`). One that fails its checks is left as it is, logged with a notice, and the game starts fresh. SIGTERM and SIGHUP are graceful: the handler sets a flag, wakes the loop and arms `alarm(1)`; the loop stops without drawing, saves (ignoring terminal write errors, since after SIGHUP the terminal is gone), restores the terminal, and re-raises the signal so the exit status reports it. A second signal, or the 1 s alarm (a stuck core), takes the old immediate path. Since 13 the client passes a SIGTERM, a SIGHUP or a closed window on to the session as leaving for good, and the session, which does the saving, has D5's limits instead of the 1 s alarm. On Windows the console handler (close, logoff, shutdown) waits up to 1 s for the loop; implemented and unit-tested, not verified in a real console.
- **Automatic saving (13)** is the SRAM autosave, and SRAM and `resume.state` at the end. It is **on** for a playable session only while a client is attached and it is the only live session that saves to the same place (the same ROM in the same save directory).
  - **The last client detaching** writes SRAM and `resume.state` once, if it was on. Then it is off until a client attaches.
  - **Two sessions of one ROM:** it goes off in all of them, attached or not. When only one is left, it stays off there until the player saves by hand in it (a state, or an SRAM export).
  - **Unknown files:** it also goes off when the save files aren't the ones this session last read or wrote, as after another session of the ROM came and went while this one was detached. So a session never automatically overwrites a save it doesn't know.
  - **While it is off, nothing is written automatically,** also not at the end. A notice says when it goes off and why, and the status line shows it (D15). Saving by hand always works.
  - **How it is checked:** just before each automatic write, on the writer thread, through the registry (D5) and the files' contents. It needs no lock of its own: a session registers before it loads, so the worst race leaves automatic saving off, never a save overwritten. Between writes a session looks for others every 2 s while attached and every 10 s while not, and it compares the files when someone attaches.
  - **Taking over:** the save by hand that turns it back on makes the files on disk known. SRAM that another session left there is kept as `.srm.bak` first, and then written over even if this session's hasn't changed.
  - **A registry that stays locked** puts a write off until the next check. The write at the last detach and the end of a session wait up to 10 s for it; at the end, and when the registry can't be read at all, the files' contents alone decide.
  - **At the end** a session looks for others before it marks itself as ending, and not after, so one started meanwhile, which waits for it, doesn't stop its last saves.
  - **Starting a ROM whose session is just ending** waits up to 10 s for its last saves, and only then loads.
  - A `run` that isn't playable doesn't count, since it never writes there, and `run --persist` saves in its own directory.
- **SRAM export and import (13):** from the save and load menus and `ctl`, to and from a file of any name; it starts out as the game's normal `.srm`. Export is how SRAM is saved by hand: it asks before replacing a file other than the normal save, and keeps `.bak` for that one. Import asks, replaces the SRAM and resets the game; a file of the wrong size is handled as at the start. SRAM isn't assumed to be a game's only save, so that memory cards can be added later.
- **`--state <state>`** (`play`, `run`): an absolute path (`~` expands), `1`–`9`, `quick` or a named state of the ROM, restored after SRAM and before the first frame. A relative path is exit 2; a missing file, a failed check or a failed `retro_unserialize` is exit 1 with a message on stderr, never a silent fresh start. In `play` it replaces the resume state for that launch (which is left as it is). `--state resume` is the resume state (12). `run` loads no SRAM or resume state by itself and writes nothing, unless it has a persist directory (12, next).
- **Headless saves (12).** A headless run saves nothing by default, so a script never touches a person's saves by accident. (`run --playable` (13) is for a person, and loads and saves as `play` does, also with `--persist`.) `run --persist <name|dir>` (or `TEMUI_PERSIST`; the flag wins) opts in: a name (`[a-z0-9_-]`, at most 32) means `<save dir>/runs/<name>/`, a value with a path separator a directory (absolute after `~` expansion), with the layout above inside it.
  - With one, SRAM loads at the start and autosaves every 10 s and on exit, and a graceful exit also writes `resume.state`. That is loaded only on request (`--state resume`, or `load_state` over the socket), so two runs over the same files start the same way. The core's own files go in its `saves/<system>/`, unless `--save-dir` says otherwise.
  - Without one, SRAM starts empty, and saving to a slot or name over the socket fails with `no_save_dir`; saving to an absolute path writes only that file. States still load from the user's save directory, so a run can start from a person's state without writing back.
  - Two runs over one persist directory: the last write wins. Nothing removes old `runs/` directories.
- **`temui saves import <rom> [<srm>]`** copies an SRAM file (default `<rom dir>/<rom>.srm`) in as the ROM's save, after saying that saves now live in the data directory and where. An existing save is replaced only after a `y` on a terminal or `--force`, and kept as `.srm.bak` first. A missing file, an unknown system or an unusable directory is exit 1. A `.srm` beside a ROM is never read or written otherwise.
- **Caveats (accepted).** SRAM is keyed by system and ROM file name (raw `.srm`, no hash, as in RetroArch), so two ROMs with one name share a save. Loading a state restores the SRAM inside it (for cores that serialize it), and autosave then writes it: loading an older state rolls the in-game save back, and after a crash the next launch resumes the last quit point, so the SRAM inside it replaces newer in-game saves (the `.bak` files help recover by hand). Named states follow the filesystem's case rules ("Boss" overwrites "boss" after a prompt on a case-insensitive one; two states on a case-sensitive one), so a save directory synced between filesystems that differ can collide. Two sessions of one ROM don't save automatically (13, above); when both save by hand, the last write wins (each file stays whole).

**State (08, 10).** `state.json` in the per-user **state** directory: `$XDG_STATE_HOME/temui` (default `~/.local/state/temui`), `~/Library/Application Support/temui`, `%LOCALAPPDATA%\temui`. It holds `{ "version": 1, "dir": …, "last_rom": { "path": …, "core": … }, "audio": { "volume_pct": …, "muted": … } }`: the directory a ROM was last launched from in the browser (08), the last ROM played by the browser or `play` with its core (for `roms.open_last`), and the audio level and mute (for `audio.volume = "last"`), saved about 1 s after a change and on exit. Every write goes through a temporary file and a rename, as 07's cores do, and leftover temporaries older than 1 h are swept at startup. A path that isn't valid UTF-8 (WTF-8 on Windows) can't go in JSON, so it isn't saved and the previous one stays. The file is disposable: one that can't be read or parsed, or has an unknown version, is logged and ignored, an unusable field is dropped alone, and the next save replaces it. 08's `browser-state.json` is still read for the directory when `state.json` has none, and never written (it stays, so an older temui keeps its directory). `run` never reads or writes state.

**Rationale.** Matches user expectations from other emulators. Saves are the user's data, so they go in the data directory rather than beside `state.json`, which is disposable. A resume state makes quitting lossless, which lets Space `q` `q` quit without a further prompt (D15) and makes a restart to apply config cheap. Standard paths keep files where users and backup tools expect them. **Lua** because the config is structured (nested tables, per-terminal values, status line layouts), will hold keybindings (11), and leads to scripting (27); a config that is code can also compute values (`os.getenv`) and be split into files. Keeping temui's own writes out of `config.lua` means the user's file is never rewritten, and state can be thrown away at any time.

**Alternatives rejected.**
- *A single `~/.temui` directory:* ignores platform conventions.
- *ZON:* parsed by Zig's std, but unfamiliar outside Zig, and no path to scripting.
- *TOML:* no parser in Zig's std, awkward for nested tables such as per-terminal values, and no path to scripting.
- *JSON:* no comments, and a poor file to edit by hand (still right for state, which temui writes).
- *Reloading config while temui runs:* every setting would need a live-change path; a restart applies changes, and 25's resume state makes it lossless.
- *Saves beside the ROMs (25):* a ROM directory may be read-only or shared, and a `.srm` there that stopped updating would mislead; `saves import` copies one in instead.
- *Automatic saving in detached sessions, or in the last of two sessions of a ROM (13):* a forgotten session would overwrite the progress made in a newer one.
- *Writing saves on the emulation loop (25):* an fsync can take tens of ms and would stutter play; RetroArch's autosave also writes on a thread.

**Risks / open questions.**
- ~~SRAM write safety: write to a temp file and rename atomically, so a crash can't corrupt a save.~~ **Closed in 25:** every save and state is written to a temp file, synced and renamed, with the replaced file kept as `.bak`.
- ~~A UI remap (11) needs a file temui writes, layered over `config.lua`.~~ **Closed in 11:** `controls.lua`, a module the config `require`s.

**Roadmap.** [08-tui-shell-and-rom-browser](roadmap/08-tui-shell-and-rom-browser.md) (browser state), [10-config](roadmap/10-config.md), [11-game-control-mapping](roadmap/11-game-control-mapping.md) (`controls.lua`), [25-persistence](roadmap/25-persistence.md) (saves, states, resume), [12-control-protocol-and-registry](roadmap/12-control-protocol-and-registry.md) (headless saves), [13-attach-detach-viewer](roadmap/13-attach-detach-viewer.md) (automatic saving, SRAM export and import).

---

## D12: Distribution — GitHub Releases from a CI cross-compile matrix

**Decision.** Publish GitHub Releases built by a CI cross-compile matrix, with checksums. Release binaries are built with `ReleaseSafe` (D4). Homebrew and Scoop come later, as do macOS signing and notarization.

**Rationale.** Zig cross-compiles every target from one host type: a Linux runner builds Linux and Windows, and a macOS runner builds macOS (which needs the SDK since 09). Releases with checksums are the minimum trustworthy channel.

**Alternatives rejected.**
- *Package managers first:* each needs its own maintenance. They come after the release pipeline is stable.

**Risks / open questions.**
- Unsigned macOS binaries are quarantined by Gatekeeper. Document `xattr -d com.apple.quarantine` until 20.
- **macOS binaries are built on a macOS runner (09).** Since miniaudio needs the macOS SDK's headers (D1), one Linux host can no longer build all six targets: CI's `cross` job builds the four Linux and Windows targets, and a `cross-macos` job on a macOS runner builds both macOS targets. The release pipeline (16) inherits this split.

**Roadmap.** [01-scaffold](roadmap/01-scaffold.md) (CI), [16-release-pipeline](roadmap/16-release-pipeline.md), [20-packaging](roadmap/20-packaging.md).

---

## D13: Observability — file logs, optional stats overlay

**Decision.** Log to a file, never to the TUI's stdout. `--verbose` raises the log level. A status line on the bottom row, outside the image, always shows the emulated fps and speed; detailed stats (presented fps, bytes/s, encode and write time, lag) are toggled into its center segment (`o`, `--overlay`). Since 06 this replaces 05's overlay drawn over the image.

`temui ls` and `temui ctl` log only with `--log-file` or `--verbose` (12): scripts call them by the thousand, and a log file per call would push the games' logs out of the directory. An instance logs its registration and each client's connection and disconnection, each command at debug level, and errors as warnings.

**Rationale.** stdout carries the terminal graphics, so writing logs there would corrupt the display. The overlay's numbers are the ones that matter when tuning renderer performance.

**Alternatives rejected.**
- *stderr logging:* still shares the terminal.
- *A log pane in the TUI:* possible later, but the file log comes first.

**Risks / open questions.**
- Cores can write to stdout themselves: snes9x 1.63 `printf`s `Map_HiROMMap` while loading a HiROM game, which would corrupt the display. **Mitigated in 05 (POSIX):** before loading a core, the session `dup`s fd 1 to a private descriptor that carries all terminal output, and points fds 1 and 2 at a non-blocking pipe. The play loop drains the pipe and logs each line as `core: stdio: …`. With logging off, fds 1 and 2 point at the null device instead. A pipe rather than the log file itself, because the logger writes at its own tracked offset (not `O_APPEND`), so two writers to the file would overwrite each other. On exit temui `fflush`es C stdio (which block-buffers a core's stdout once fd 1 is a pipe), drains the pipe, then restores fds 1 and 2. A panic or signal restores them too, so traces and the exit summary reach the terminal. Verified with snes9x, a LoROM game in Ghostty and a HiROM game in Rex ([results](bench/05-play-loop.md)).
- **Not contained on Windows yet:** containment is a no-op there, so a core's output can still corrupt the display. A fix has to redirect the C runtime's stdout and stderr, not only the console handles.

**Roadmap.** [01-scaffold](roadmap/01-scaffold.md) (file logging), [05-play-loop](roadmap/05-play-loop.md) (overlay).

---

## D14: Testing — an in-repo test core, golden images, benchmarks

**Decision.** A tiny, permissively licensed test core written in Zig inside the repo, so CI never downloads anything. Golden-image tests for each renderer, unit tests for pixel-format conversion and protocol encoding, and a throughput benchmark for each renderer.

**Rationale.** Real cores are GPL, large, and fetched over the network, so CI that depends on them is slow and flaky. A test core gives deterministic frames, audio, input echo, SRAM and serialization.

**Tests assert behavior, never speed (10).** A loaded machine is only ever slower, so a test that bounds how fast something happens fails for reasons that aren't bugs.
- A test waits for a condition, never for a fixed time: it polls with a deadline that fails naming what it waited for (`src/testing/wait.zig`), and smoke-test steps wait for the log line or output the previous key should cause (`Step.log`, `Step.out`). The deadline is a hang guard: generous, not a speed check.
- Time-driven logic (the watchdog, holds, pacing) is tested on a fake clock, stepped by the test.
- Bounds that hold on any machine stay: a wake is never early, a wait doesn't spin (its CPU time is a fraction of the time waited), a run has no more frames than the core's rate allows.
- Speed is measured, never asserted, by opt-in steps that report numbers and never fail: `zig build bench-wake` (deadline wake accuracy), `zig build bench-memory` (reads by bus address), `zig build bench-delay` (key press to drawn frame), `temui-bench`. CI runs `zig build test --test-timeout 2m`, so a hang names its test; `scripts/stress-tests.sh` runs the tests repeatedly beside a busy loop per CPU to shake out flakes.
- `zig build test` runs the unit tests in several processes at once (shards: `scripts/test_runner.zig`, `-Dtest-shards=N`), so a test may not depend on which tests ran before it in its process, nor share a file, port or directory with another.

**Alternatives rejected.**
- *Downloading real cores in CI:* network-dependent, slow, and the cores change daily.
- *Committing real cores to the repo:* GPL obligations and binary bloat.

**Risks / open questions.**
- Real-core behavior (environment-callback coverage) is verified manually per cycle, not in CI.

**Roadmap.** [01-scaffold](roadmap/01-scaffold.md) (`zig build test`), [03-libretro-host-and-test-core](roadmap/03-libretro-host-and-test-core.md), [04-renderers](roadmap/04-renderers.md).

---

## D15: Interaction model — modal (game mode / TUI mode)

**Decision.**
- **Game mode:** all input goes to the session shown. A later item lets game mode attach to N instances and send the same input to all of them at once.
- **The mode belongs to the session (13),** not to the terminal. Switching it in one client switches it in all, with a notice in the others, so no client is left holding the game paused; keys held through the switch act only once pressed again. It is remembered while the session is detached: a client starts in the mode the session is in, and in game mode if there was never a client. **Attaching and detaching never change the game's state:** running, paused, speed and mode stay as they are.
  - A client whose terminal reports no key releases stays in TUI mode, without pausing or affecting the others.
  - A **watch-only** session (D5) has no game mode, isn't dimmed, and isn't paused by menus; the status line says `watching`.
- **The vim model (06):** game mode is insert mode, TUI mode is normal mode.
  - The **mode key** leaves game mode: Esc where a lone Esc is unambiguous (the kitty keyboard protocol, Windows console input), and a Ctrl chord on every path, Ctrl-] by default (`input.mode_key`, 10; `--mode-key` is its alias). Without the protocol a plain Esc can't be told apart from the start of another key's escape code, so it does nothing in game mode there.
  - The **leader** is Space by default (`input.leader`, 10), in both modes, and opens a which-key menu listing the TUI keys plus `q` the session menu (25, 13), `r` reset (08), `c` controls (11), and over a game `s` save state and `l` load state (25). Below, "Space" means the configured leader.
  - **Configurable leader and mode key (10).** Both are key names (`keyname.zig`): `space`, one printable character, `f1`–`f12`, `ctrl-<key>`, or Ctrl with a named key (`ctrl-tab`, `ctrl-enter`, `ctrl-backspace`, `ctrl-esc`; `return` and `escape` read as `enter` and `esc`); `ctrl+` reads as `ctrl-`. The mode key must be one of the Ctrl chords. Ctrl-C is reserved for quitting and refused. The rest is the user's choice: Ctrl-H, -I, -J, -M, -[ and the named-key chords arrive as plain Backspace, Tab, Enter or Esc without the kitty keyboard protocol, and some are terminal or OS hotkeys (Ctrl-Tab switches tabs in many terminals), so the `config init` template warns about them rather than validation refusing them. A Ctrl chord with a named key is its own key: it never matches the plain key, nor a binding on it. The leader can't be the mode key, Esc, Enter, Ctrl-C or a modifier (validation errors). The leader **always wins**: it is checked before every other binding in game mode, TUI mode and the browser, so no action or game binding (11) can take it. In the browser's `/` and `:` prompts a printable leader is typed as text, as Space is, while a function-key or chord leader still opens the menu. At startup the leader is scanned against the TUI, browser, speed and game bindings, and each binding it shadows is logged and named once in a transient status-line notice (8 s); unknown config keys (D11) use the same notice. The help and hint text name the configured leader. Boxes (help, prompts) still take every key.
  - **In game mode** (follow-up to 09), Space opens the leader menu without changing the mode or the picture's brightness: the status line still says `GAME`, and the game keeps running at its speed. Opening it releases every button (the held set on release-event paths, the fixed holds on legacy), no key reaches the game while it is open, and a key held through it acts only once pressed again. It lists everything but "back to game", and its actions stay in game mode: `a`'s audio menu, the `r` and `q` prompts and the browser trip all return to game mode. Space or Esc closes it (on legacy, Esc after the decoder's timeout); the mode-key chord does nothing while it is open, as in TUI mode. Space is reserved from game bindings (`keyname.reservedWhy`, 11). Known limitation: on the legacy path, holding Space auto-repeats as fresh presses and toggles the menu, as in TUI mode; accepted for now.
  - **Reset** (08) is Space `r`, after a confirmation, in `play` and in the browser's games alike: it calls `retro_reset` (the console's reset button), and the game keeps its paused or running state; a paused game is stepped one frame so the screen shows the reset. It is in the leader menu only, like `q`. Power cycling isn't offered.
  - **Esc backs out** one layer (a prompt or submenu, then the menu). With nothing open in TUI mode over a game it returns to game mode where Esc is the mode key (08), so Esc toggles between the modes; elsewhere it does nothing. Only a press toggles, never a repeat or release. In the ROM browser, Esc with nothing open closes the panel (13), to the game or the empty screen.
  - **TUI mode pauses the game** (25; it used to keep running), with every button released on entry, and **dims its picture** (to about 40 % brightness, on every renderer; 08), so it is clear the game isn't being controlled. The game runs only in game mode, and only when not paused with `p`. Game mode draws it at full brightness. A key held through the return to game mode acts only once pressed again. Exception: with game input disabled (no kitty protocol or Windows console input) there is no game mode to return to, so TUI mode doesn't pause, and `p` pauses and resumes the game directly.
  - **Pause and frame step (25).** In TUI mode `p` (direct or Space `p`) toggles whether the game stays paused on the return to game mode; in game mode `p` is reached only as Space `p`, which pauses or resumes at once, so it never collides with a game binding. The status line says `paused` while the game isn't advancing and `paused (p)` for a pause that will last into game mode. While paused, in TUI mode **or** game mode, `.` steps one frame, once per press and per key repeat (kitty repeat events, legacy auto-repeat, Windows key-down repeats), so holding it steps at the OS's repeat rate. In game mode a paused game gets no keys except that held game buttons apply to each stepped frame (frame-by-frame input), and `.` reaches the game only while it is running.
  - **Leaving, detaching and ending (25, revised in 13).** Space `q` opens the **session menu**, in place of the leader menu: `q` closes temui and ends the attached session, `x` ends the session (25's `r`, which closed the ROM), `d` detaches it and leaves it running, and `b` opens the session browser. After `x` or `d`, a client started as `temui` shows the empty screen; `play` and `attach` exit. Leaving waits until the session has saved and ended. A closed window or a SIGTERM to the client ends the session as `q` does; a client that crashes or is killed only detaches. The menu is the confirmation: neither `q` nor `x` asks again, whether or not anything will be saved automatically (D11), unless other clients are attached (below). Esc or Space closes it; a repeat, a release or a chord does nothing. Ctrl-C always asks: a second Ctrl-C within 3 s quits (the first shows a transient prompt and keys keep working), even when quitting is lossless, because a stray Ctrl-C is easy to press. The browser's own quit prompt is unchanged. Ctrl-C twice does what `q` `q` does; while the client waits for the session to end, another one stops the waiting, not the saving. A watchdog thread quits at once on two Ctrl-Cs when the loop has been outside its event wait for ≥ 1 s (a stuck core or a blocked terminal write): best-effort restore, a stderr line, `_exit(130)`, saving nothing.
- **Several clients on one session (13):** any number of terminals can show and play one session, each with its own renderer, size and frame rate.
  - **Leaving:** `q` `q`, Ctrl-C, a closed window and `d` only detach a client while others are attached; the last one to leave ends the session. The session decides this (D5), so two clients leaving at the same moment end it. `q` `x` ends it for everyone, and asks first when others are attached, naming how many.
  - **Panels** (the browsers, controls, named states) are each client's own. While one is open the game is paused; the others say so and keep the picture. If that client leaves or dies, its pause ends with it.
  - **The status line shows the number of clients** when there is more than one (`2 clients`). With no count shown, leaving ends the session.
- **Automatic saving in the status line (13, D11):** a small red glyph while automatic SRAM saving is off, a small text-colored one while automatic state saving is on, never both, and neither when only SRAM is automatic. They differ in shape, not only in color, and have a plain-text form without `status_line.icons`.
- **TUI mode:** vim-style keys. `h`/`j`/`k`/`l` = left/down/up/right, `?` = help, `/` = search, plus Enter and arrow-key equivalents.
- **Empty screen (13):** `temui` with no arguments, or whose session has been ended or detached, shows nothing but the status line, with a short hint of the keys. `e` (or Space `e`) opens the ROM browser and Space `q` `b` the session browser; help, the leader menu and Ctrl-C work as in TUI mode, and what needs a game isn't offered. With `roms.open_last` on (10), `temui` launches the last ROM played instead, or, if that ROM or its core is gone, opens the ROM browser in its directory and says why. Until 13, `temui` opened the browser by itself.
- **ROM browser (08):** a directory browser, which opens in the directory a ROM was last launched from (D11), else `roms.dir` (10), else the working directory. There is one form of it (13): the bordered panel, with or without a game behind it, and full-screen only in a window too small for the panel. Esc, with nothing left to back out of, closes it, to the game if there is one, else to the empty screen. It shows one directory at a time, its subdirectories then its ROM files (by extension, with each ROM's system), and re-reads it every time it is shown. Paths are logical, as in a shell: `..` is removed lexically and symlinks are resolved only when reading or launching. Reads run on a thread, so a slow mount never freezes the TUI (a detached `std.Thread` rather than an `io.concurrent` future, which must be awaited or cancelled: a read stuck in the kernel, as on a hard NFS mount, allows neither, and quitting doesn't wait for it): after 250 ms a "Reading…" notice appears, and Esc abandons the read. The startup read falls back to the working directory after 3 s, and a missing `roms.dir` is a warning (log and notice), not an error. Its keys:
  - `j`/`k`/arrows, `g`/`G`/Home/End and PgUp/PgDn/Ctrl-U/Ctrl-D move; `l`/`→` and Enter go into a directory; `h`/`←` goes to the parent with the directory just left selected; Enter on a ROM launches it (installing a missing core after asking, D4); `R` re-reads.
  - `/` filters incrementally (whitespace-separated, case-insensitive substrings); Enter keeps the filter, Esc clears it.
  - `:` opens a path prompt (absolute, relative or `~`) with Tab/Shift-Tab completion; Enter goes to a directory or launches a ROM.
  - `~` jumps to `roms.dir` (10), also from the leader menu; with none set, a notice says how to set one.
  - `?` shows help generated from the dispatch tables; in a text prompt `?` is typed like any other character.
  - Space opens the browser's leader menu (its actions, "back to game" when a game is loaded, and `q`).
- **Opening the ROM browser over a game (08):** in TUI mode over a game in `temui`, `e` (and Space `e`, "ROM browser") **pauses the game**, releases every button and shows the browser in the ROM's directory with the ROM selected. The game stays loaded, and its session attached. `i`, the menu's "back to game", or Enter on the loaded ROM return to it, resuming only if it was running before `e`. Opened with `e` from game mode's leader menu, the browser returns to game mode. Enter on another ROM asks first, then ends that session (which saves as D11 says) and launches the new one. Esc, once nothing is left to back out of, returns to the game as `i` does. With a game loaded the browser is a bordered panel over it, the game dimmed around it as in TUI mode and darker still behind the panel's text (kitty graphics; half-block and ASCII give the panel a plain background); a window too small for the panel shows the browser full-screen. `temui play` has no ROM browser, and `e` is unbound there.
- **A ROM that already has a session (13),** one that saves to the same place (D11): `play` and the ROM browser ask first, whether to **attach** to it, **start another** (which saves by hand only) or **cancel**. With several, attach opens the session browser. `run` and `ctl spawn` never ask.
- **Session browser (13):** Space `q` `b`, over a game, on the empty screen or in the ROM browser. A panel with every live session: name or id, ROM, state, speed, fps, uptime, `--frames` progress, and whether it is attached, here or elsewhere. Sessions that start or end elsewhere appear and disappear within a second. `j`/`k`/arrows move; `a` or Enter attaches, which detaches the session shown; `x` ends the selected one after a confirmation; `d` detaches the one shown; `?` help; Esc closes. Over a game it pauses it as the other panels do, and that pause ends before another session is attached, so a running game runs on. The command palette stays in 14.
- **Audio menu (09):** Space `a` ("audio", in `play` and over a browser game) opens a second menu layer: `m` mutes or unmutes, `k` (or ↑) raises the volume by `audio.step` points (20 by default, 10; volume is a percent, clamped at 0 and 100), `j` (or ↓) lowers it, either one unmuting from the volume kept while muted (muted at 60 %, `k` plays at 80 %), and it stays open after each until Esc or Space closes it (one layer). Its header shows the volume and whether audio is muted, or why there is no audio, in which case its keys do nothing. Its key list comes from its own dispatch table, as the leader menu's does. The status line's right segment shows the setting before the fps: `vol 80%`, `mute 80%` with the kept volume struck through (SGR 9; a terminal without it shows plain `mute 80%`), or `no audio` when there is no output. With `status_line.icons` (10) set to `nerdfont`, or `auto` in a terminal that ships the Nerd Font symbols (Ghostty, Rex, kitty 0.36+, WezTerm, from XTVERSION then `TERM_PROGRAM`), the words become 󰕾 and 󰖁 (U+F057E, U+F0581). The status line's segments are component lists, set per screen by `status_line.game` and `status_line.browser` (10).
- **Save states (25):** Space `s` ("save state") and Space `l` ("load state"), menu only, over a game in game or TUI mode (never in the browser's own menu), open a second layer like the audio menu: `1`–`9` save to or load that slot, `e` opens the named-state explorer; Esc or the leader backs out one layer. Since 13 the save menu also exports SRAM and the load menu imports it, at a path that is typed, with completion (D11). Each slot line shows its save time (`3  12-10 14:02`) or `empty`, dimmed in the load menu. A slot key acts, closes the menu and returns to the mode it was opened from, with a notice ("Saved slot 3", "Loaded slot 3", "slot 3 is empty", or why a load was refused, D11). The menus don't pause: a save captures the frame when the slot key is pressed. Saving overwrites without a prompt (the replaced state is kept as `.bak`). A paused game shows a loaded state at once (load, step one frame with its audio dropped, load again, so the next step starts from the saved frame). A core that can't serialize keeps the items, which say "this core doesn't support save states".
  - **Quick keys:** `input.quick_save` (Ctrl-S) writes `quick.state` and `input.quick_load` (Ctrl-L) loads it, at once, in game and TUI mode over a game ("Quick saved", "Quick loaded", "no quick save"). They are checked right after the leader and the mode key, never reach the game, and are reserved from game bindings like the leader (`keyname.reservedWhy`). Each is a Ctrl chord or a function key, and must differ from the leader, the mode key, the other and Ctrl-C (validation errors). A box (help, prompt) takes them as it does any key.
  - **Named-state explorer:** Space `s` `e` and Space `l` `e` open a bordered panel over the dimmed game, which is **paused** while it is open, every button released, and resumed on close only if it was running, as the controls screen is. It lists the ROM's named states, newest first, with their times. List keys, in both modes: `j`/`k`/arrows, `g`/`G`/Home/End, PgUp/PgDn/Ctrl-U/Ctrl-D; `/` filters incrementally (Enter keeps it, Esc clears it); `d` deletes after a confirmation; `?` help from the dispatch tables; Esc closes. **Load mode** opens in the list, and Enter loads the selected state and closes ("Loaded 'boss'"). **Save mode** opens with a name prompt focused below the list: typing edits it, `↑`/`↓` move the selection, Tab completes the typed text to the first name at or after the selection that starts with it (case-insensitive) and Tab / Shift-Tab cycle through the matches, Enter saves (asking "Overwrite 'boss'?" when that file exists) and closes ("Saved 'boss'"), Esc goes to the list, where Enter saves over the selected entry after the same confirmation and `n` reopens the prompt. Names are 1–64 characters (and at most 160 bytes of UTF-8), printable, none of `/ \ : * ? " < > |`, no leading `.` or trailing space or `.`; a refused character is refused as it is typed, with the reason. An empty list shows "No named states yet" (in load mode, how to make one). The leader closes the explorer from every layer but the prompt, where a printable leader is typed as text; Ctrl-C closes it and goes on to quit; in the list the quick keys act as elsewhere.
- **Framerate menu (12):** Space `f` ("framerate") opens a second layer, like the audio menu, for this game: `+` (or `=`) and `-` one speed step, `0` 1×, `p` pause or resume, `.` one frame while paused. The leader menu no longer lists `+`, `-` and `0`; the keys that work without the leader are unchanged.
  - **Sync all:** its `s` opens a third layer with the same keys for **every running temui**, headless runs included. `+` and `-` move each from its own speed; `p` pauses all if any is running, else resumes all; `.` steps only the paused ones. A notice says how many changed, were skipped (running, for `.`; covered, for `.` and resuming) or failed. It works through the registry (D5) on a thread, so a slow instance never stalls this game, and it works even if this instance's own server failed.
  - Both stay open after every key, so `p` then `.` `.` `.` walks through frames; Esc or the leader backs out one layer.
- **Control from outside (12):** a client's pause, speed change or `kill` shows as if done from the keyboard. Its `pause` or `resume` acts at once in either mode and also sets what `p` toggles, whether the game stays paused on the return to game mode. When the session ends, by `kill` or by itself, `temui` shows the empty screen with a notice (13), and `play` and `attach` close and say why on stderr: exit 0, or 1 if it ended with an error or vanished.
- **Speed keys in game mode (08):** `+` (or `=`), `-` and `0` change the speed in game mode as in TUI mode, once per press. They are reserved for this, never RetroPad buttons, since a game is unlikely to need them.
- **Controls screen (11):** Space `c` ("controls", menu only) in the browser and over a game, in TUI or game mode. A tree like the browser: system list → system view (controllers as tabs, button rows) → binding prompt, confirmation or help. From the browser it opens at the system list; over a game, at the game's system, as a panel over the dimmed game, which is **paused** while the screen is open (the backdrop is a still frame) and resumed on close only if it was running; every button is released. Closing returns where it was opened (game mode if opened from game mode). Keys: `j`/`k`/arrows; `l`/`→`/Enter open a system; `H`/`L` and Shift-Tab/Tab switch controllers (no wrap); `h`/`←` up; Enter binds (prompt); Backspace/Delete unbind; `a` adds a controller (refused at max); `d` removes the last (confirmation when bound; refused at 1); `R` resets the system out of `controls.lua` (confirmation; notes when `config.lua` sets the system itself, which applies from the next start); `?` help from the dispatch tables. **Esc** backs out one layer (prompt, confirmation/help, system view, system list, closed); the **leader** closes it from any layer but the prompt, where it is refused as reserved like any key; **Ctrl-C** closes it from every layer and goes on to the quit confirmation. The prompt refuses reserved, non-bindable keys and chords with the reason and keeps waiting, ignores repeats and releases, and asks before moving a key bound elsewhere ("`k` is controller 1 B. Enter: move it here · Esc: cancel"). Every change applies at once (to the running game when it is that system) and is saved at once (D11). It works on every input path; with game input disabled the prompt captures what the legacy decoder sees.

**Rationale.** Games need every key, so frontend controls need a separate mode. The ambiguity of a bare Esc without the kitty protocol is a hard terminal constraint, not a preference.

**Alternatives rejected.**
- *Modifier chords for every frontend action (RetroArch-style hotkeys):* collide with game input and with terminal shortcuts.
- *A non-modal UI:* can't give a game full use of the keyboard.

**Risks / open questions.**
- ~~The default fallback leader key must not clash with common terminal or tmux bindings (Ctrl-B, Ctrl-A).~~ **Closed in 06:** Ctrl-] (telnet's escape, unbound in tmux and common terminals), changeable with `--mode-key`. On some non-US layouts it is awkward to type; the README says so.
- ~~Quit prompts guard against losing progress. If 25 adds a resume save state on quit, they could be relaxed.~~ **Closed in 25:** Space `q` opens a quit menu (`q` quit, `r` close the ROM; since 13 the session menu) that is itself the confirmation; Ctrl-C still needs a second press within 3 s.

**Roadmap.** [06-keyboard-input-and-modes](roadmap/06-keyboard-input-and-modes.md), [08-tui-shell-and-rom-browser](roadmap/08-tui-shell-and-rom-browser.md), [11-game-control-mapping](roadmap/11-game-control-mapping.md), [14-sessions-and-command-palette](roadmap/14-sessions-and-command-palette.md), [22-multi-instance-input-broadcast](roadmap/22-multi-instance-input-broadcast.md), [25-persistence](roadmap/25-persistence.md) (save states, pausing TUI mode, the quit menu), [12-control-protocol-and-registry](roadmap/12-control-protocol-and-registry.md) (framerate and sync menus), [13-attach-detach-viewer](roadmap/13-attach-detach-viewer.md) (session menu, empty screen, session browser, several clients).

---

## Terminal support tiers

| Tier | Terminals | Renderer | Input |
|---|---|---|---|
| 1 — full | kitty, Ghostty, WezTerm, Rex | kitty graphics, double-buffered; shm → file → inline zlib (inline zlib first in Rex) | kitty keyboard protocol |
| 2 — truecolor | any truecolor terminal (incl. Windows Terminal) | half-block | kitty protocol if present, or the Windows console API; otherwise game input is disabled (TUI keys only) |
| 3 — basic | anything else | ASCII | as tier 2 |

tmux is best-effort: kitty graphics needs `allow-passthrough`, and half-block works.

## Project-wide constraints

- Runtime prerequisites: nothing beyond the OS, a terminal, and network access the first time a core is fetched.
- MIT license. No GPL code is linked into the binary.

## Out of scope (project-wide, until revisited)

- Hardware-rendered cores (N64, hardware-rendered PS1, etc.), shaders, netplay, RetroAchievements, rewind, box-art/ROM scraping.
- Network (TCP) control; control is local-only.
- The embeddable `libtemui` C-ABI library and Python/Gym wrappers are backlog items ([18](roadmap/18-python-client.md), [19](roadmap/19-libtemui-embed.md)) built on top of the control protocol, not part of the MVP.

## Risk register

| Risk | Status | Retired by |
|---|---|---|
| Kitty-graphics throughput at 60 fps per transport, in kitty / Ghostty / WezTerm / Rex | **retired for Ghostty and Rex** (all transports pass 60 fps; [results](spikes/02-terminal-graphics.md)); confirmed through the production renderer in 04 ([results](bench/04-renderers.md)); kitty, WezTerm, SSH, tmux not measured | [02](roadmap/02-spike-terminal-graphics.md), [04](roadmap/04-renderers.md) |
| Terminal capability detection is reliable | **implemented in 04**: DA1 sentinel plus a 500 ms hard timeout, kitty transports probed at startup; verified live in Ghostty 1.4.0 and Rex (`temui detect`); kitty, WezTerm, tmux and a dumb terminal covered by recorded-reply unit tests; not measured over SSH | [02](roadmap/02-spike-terminal-graphics.md), [04](roadmap/04-renderers.md) |
| Zig std TLS loads system certificates on Linux and Windows | **retired in 07**: `temui core install snes` succeeded against the real buildbot on linux and macOS (x86_64, aarch64) and windows-x86_64 ([run](https://github.com/jnschurig/temui/actions/runs/46346380204)); rechecked weekly by `network.yml` | [07](roadmap/07-core-acquisition.md) |
| `.sig` (`RACSIG01`) core signatures can be verified | **retired in 07**: verified against libretro key 1 (key 2 is built in as a standby) on linux-x86_64, linux-aarch64 and windows-x86_64; macOS publishes no `.sig` (trust on first download, D4) | [07](roadmap/07-core-acquisition.md) |
| Windows AF_UNIX works at runtime | **retired in 12**: listen, connect, data each way, close and event wakes pass on windows-x86_64 and windows-aarch64 through Winsock ([run](https://github.com/jnschurig/temui/actions/runs/50953331847)); the named-pipe fallback isn't needed | [12](roadmap/12-control-protocol-and-registry.md) |
| Cross-platform shared memory for frames | **retired in 12**: a file in the runtime directory mapped by both sides; tests pass on all six CI runners ([run](https://github.com/jnschurig/temui/actions/runs/51220738879)) | [12](roadmap/12-control-protocol-and-registry.md) |
| SDL3 gamepad-only static build on all six targets | open | [15](roadmap/15-gamepad.md) |
| Cores writing to stdout corrupt the display (snes9x does; D13) | **retired on POSIX in 05**: fds 1 and 2 go to a pipe drained into the log; verified with snes9x in Ghostty and Rex ([results](bench/05-play-loop.md)); **open on Windows** (containment is a no-op there) | [05](roadmap/05-play-loop.md) |
| Timer precision on Windows | **implemented in 05**: high-resolution waitable timer, wake tolerance unit-tested on the Windows CI runners; not measured in a real console | [05](roadmap/05-play-loop.md) |
| Audio pacing holds the core's frame rate without drift or crackle | **retired in 09**: 600 s at 1× in Ghostty and Rex, 59.98 fps (0.03 % from 60), buffer 66–80 ms, 0 underruns, no crackle by ear ([results](bench/09-audio.md)) | [09](roadmap/09-audio.md) |
| Playing through a client feels like the in-process `play`: at most 2 ms more from key to picture, and sound without drift, crackle or underruns (D8, D10) | open; baseline recorded ([results](bench/13-sessions.md)) | [13](roadmap/13-attach-detach-viewer.md) |
| Buildbot coverage of the six targets | **verified** — see below | — |

## Verified facts (2026-11-23)

**Buildbot.** The stable channel (`/stable/1.22.2/`) ships one `RetroArch_cores.7z` per platform (linux/x86_64, windows/x86_64) and no per-core zips. It has no macOS cores and no arm64 builds. The nightly channel has one deflate zip per core:

| target (buildbot dir) | snes9x | fceumm | nestopia | gambatte | sameboy |
|---|---|---|---|---|---|
| linux-x86_64 (`linux/x86_64`) | ✓ | ✓ | ✓ | ✓ | ✓ |
| linux-aarch64 (`linux/aarch64`) | ✓ | ✓ | ✓ | ✓ | ✗ |
| macos-x86_64 (`apple/osx/x86_64`) | ✓ | ✓ | ✓ | ✓ | ✓ |
| macos-aarch64 (`apple/osx/arm64`) | ✓ | ✓ | ✓ | ✓ | ✓ |
| windows-x86_64 (`windows/x86_64`) | ✓ | ✓ | ✓ | ✓ | ✓ |
| windows-aarch64 | — no platform directory — | | | | |

Each nightly directory also has `.index-extended` (date, CRC32, filename) and per-core `.sig` files.

**Zig.** Latest stable is 0.17.1. In its std:
- `std.zip` extracts store and deflate entries.
- `std.http.Client.fetch` downloaded `snes9x_libretro.so.zip` from the buildbot over HTTPS on macOS (200, 988,900 bytes, identical to curl).
- `std.Io` implements AF_UNIX listen/connect on Windows through AFD, gated on a minimum target of `win10_rs4`.

**Rex.** Supports kitty graphics fully since mac 0.1.0-preview.19 / server preview.5, including file and shared-memory transport (the server rewrites local reads for remote clients). Supports the kitty keyboard protocol. There are open reports of lower kitty-graphics frame rates and high CPU on large animation frames, and inline images ≥10 MB are dropped. In spike 02, preview.19 passed 60 fps with every transport. Its shm and file paths cost about 2× the terminal CPU of inline zlib.

**Ghostty (1.4.0, spike 02).** Re-sending one kitty image id every frame flickers severely on inline raw frames. Alternating two ids fixes it.

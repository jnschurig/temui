# 30 · Rex plugin

> Seed prompt for `/spec-and-dev docs/roadmap/30-rex-plugin.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Inside [Rex](https://www.superlogical.com/rex/docs/what-is-rex.md), see and manage many temui sessions in Rex's own panes, and start a game from Rex's file browser.

## Before anything else: recheck Rex's API
Rex's block-plugin API was days old, experimental and undocumented when this seed was written, so **the baseline below is expected to be out of date**. Do this before the requirements interview, and bring the differences to it:
1. Record `rex version` (the release and API revision) and read every Server & CLI and Mac release after `1.1.0-preview.3`, in the Superlogical MCP server or on Rex's site.
2. Search the Rex docs for block plugins, `rex.block_type`, `rex.tui`, `rex.plugin` and `open.handlers`, and the feedback for the same.
3. Compare `rex block types --json` and `rex api list` with the baseline.
4. Repeat the probes marked *tested* on a throwaway server (`rex server run --listen unix:///tmp/… --state-dir … --config …`, with `REX_SERVER`, `REX_BLOCK` and `REX_SESSION` unset), never on the user's own.
5. Update the baseline here, then revise the scope: drop workarounds Rex no longer needs, and add what it now makes possible.

### Baseline (2026-12-23, Rex 1.1.0-preview.3, API revision 65)

| Area | State | Source |
|---|---|---|
| Custom blocks | Terminal UI only; "other UI types coming later" | changelog |
| Lua blocks | `rex.plugin{ name, module }` in `init.lua` loads a file that calls `rex.block_type`. Fields seen: `name`, `title`, `description`, `options`, `create`, `draw`, `close`, `key`, `keys`, `on`, `events`, `methods` | tested |
| `rex.tui` | Lists, text fields, wrapped text, key hints, images | changelog |
| Claiming file types from Lua | Not possible: `rex.block_type` ignores `open` | tested |
| `open.handlers.<mime>` | A Lua block with an `open` method, set as the handler, was passed over for the built-in viewer | tested |
| ROM media types | `.nes`, `.sfc`, `.smc`, `.gb`, `.gbc`, `.gba` and `.bin` stand-ins were `application/octet-stream`, `.zip` was `application/zip`. No matching by extension found, so a handler must decline what isn't a ROM (`declined`) | tested |
| File browser selection | `selected` returns the path of the selected file, `com.superlogical.fs.browser` | API; the round trip is untested, as it needs an attached client |
| Plugins as external programs | `rex.plugin` also takes a `command`, and may be able to claim types; its protocol is undocumented | binary, untested |

## Context
- D5 — one instance per pane; Rex owns splits, focus, balance and layout. Instances outlive the panes that show them.
- D6 — the plugin is a client like any other: it calls the `temui` CLI (`ls --json`, `ctl`, `run --detach`, `attach`) and needs no private API. If it lacks something, add it to the CLI or protocol for everyone.
- D7 — temui draws the frames, in an ordinary terminal pane, with the renderer it already uses in Rex. The plugin never draws them.

## In scope
- `integrations/rex/`: a Lua plugin and how to install it. The binary neither contains nor needs it.
- **Session manager block:** a live list of what `temui ls --json` reports, which can stay open as a side pane. Its keys:
  - `n` starts a playable session and `a` attaches the selected one, each in a new pane, after asking where to split: `h`/`j`/`k`/`l` for left/down/up/right, Enter for right, Esc to cancel.
  - `d` closes the selected session's pane; the session keeps running.
  - `x` kills the selected session and closes its pane. It asks first when another client watches it.
  - `b` balances the splits.
  - Pause and speed keys act on the selected session.
- The same operations as Rex actions, so they are in its command palette and can be bound to keys.
- An option that opens a pane for each new headless run as it appears, and closes it when the run ends.
- **ROMs from Rex's file browser:** opening a ROM plays it in temui. If Rex still can't give a plugin a file type, an action on the selected file instead, with a suggested key.

## Out of scope
- Drawing game frames in a custom block.
- Plugins for other terminals or multiplexers.
- Rex on another host than the instances (local only, D6).

## Acceptance sketch
- The recheck is done, and the baseline above carries the new date and version.
- From the session manager alone: start two sessions in splits, detach one (its pane closes, `temui ls` still lists it), attach it again on another side, balance the splits, then kill both.
- An instance spawned with `temui ctl spawn` appears in the list within a second or two.
- A ROM selected in Rex's file browser starts in temui beside it; other files still open in Rex's viewer.
- Without the plugin, temui behaves the same in Rex as before.

## Depends on
- [12](./12-control-protocol-and-registry.md) — protocol, registry and the CLI.
- [13](./13-attach-detach-viewer.md) — `temui attach` and playable instances.

## Open questions for the cycle's interview
- What did the recheck change?
- The oldest Rex version to support, and what the plugin does on an older one?
- How is the plugin tested: on a throwaway Rex server in CI, or by hand with recorded results?
- Poll `ls --json`, or keep a longer-lived client that streams changes?
- How does the plugin know which pane shows which session: block labels, or its own state?

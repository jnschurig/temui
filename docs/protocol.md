# The control protocol, version 1

Every running game (`temui play`, `temui run --headless`, and the browser while a game is loaded) is an *instance*: it listens on a Unix domain socket, on Windows too, and takes commands as lines of JSON. Scripts can pause it, step it, press buttons at exact frames, save and load states, read and write memory, and fetch frames. Decisions D5 and D6 in [decisions.md](decisions.md) say why it works this way.

`temui ctl` has subcommands for most of the commands here, such as `watch-ram` for [`watch_ram`](#watch_ram), and `temui ctl <instance> raw` sends lines as they are, for when nothing else can open the socket.

- [Finding an instance](#finding-an-instance)
- [Framing](#framing)
- [Handshake](#handshake)
- [Requests and replies](#requests-and-replies)
- [Commands](#commands)
- [Events](#events)
- [Error codes](#error-codes)
- [Compatibility](#compatibility)
- [The shared-memory frame file](#the-shared-memory-frame-file)
- [A session with socat and jq](#a-session-with-socat-and-jq)

## Finding an instance

`temui run --headless --detach` prints the new instance's id once it is listening. `temui ls --json` lists all of them, as an array of [`info`](#info) results. Both use the *runtime directory*:

| System | Runtime directory |
|---|---|
| Linux | `$XDG_RUNTIME_DIR/temui`, else `/tmp/temui-<uid>` |
| macOS | `$TMPDIR/temui`, else `/tmp/temui-<uid>` |
| Windows | `%LOCALAPPDATA%\temui\run` |
| any, when set | `$TEMUI_RUNTIME_DIR` |

On Linux and macOS, `/tmp/temui-<uid>` is also used when the default directory's path is too long for a socket. The directory is private to its user (mode `0700`), and that is the only access control: whoever can open the socket can do everything below.

An instance has up to four files there, named by its id:

| File | |
|---|---|
| `<id>.json` | Metadata: the `instance` object of the [handshake](#handshake), `socket` included. Written once the socket listens, and again when `ending` changes. |
| `<id>.sock` | The socket. |
| `<id>.frame` | The [shared-memory frame file](#the-shared-memory-frame-file). |
| `<id>.lock` | Locked for as long as the instance lives. |

An instance that crashed leaves its files behind until the next `temui ls`, `temui ctl` or instance start removes them. So a `<id>.json` may name a socket that nobody listens on; run `temui ls` first, or treat a refused connection as a dead instance.

## Framing

Both ways, one JSON object per line, in UTF-8, ended by `\n`.

- A request line is at most 4 MiB. A longer one gets `line_too_long`, and the instance closes the connection.
- Reply lines can be longer than that, up to 8 MiB.
- A client that doesn't read is disconnected once 8 MiB of output are waiting for it, not counting [`ram`](#watch_ram) and [`audio`](#listen) events, which are dropped instead. It never slows the game down.
- Up to 16 clients can be connected at once. One more gets `too_many_clients`, and is disconnected.
- A client may shut down its sending side and still read: it gets the replies to everything it sent, then the connection closes. Once those requests are done it no longer counts as a [client that joined](#join); it stops being a [viewer](#attach) at once, and its [watch](#watch_ram) ends, so keep the sending side open to receive events.

## Handshake

The first request must be [`hello`](#hello), with the protocol version the client speaks. Anything else gets `handshake_required`; the connection stays open for a `hello`. A version the instance doesn't speak gets `unsupported_protocol`, with the versions it does speak in `supported`, and the connection closes.

```json
{"id":1,"cmd":"hello","protocol":9}
{"id":1,"ok":false,"error":{"code":"unsupported_protocol","message":"protocol 9 isn't supported; this instance speaks 1","supported":[1]}}
```

## Requests and replies

A request has an `id` (a whole number or a string, the client's choice), a `cmd`, and the command's own fields. An unknown field is an error, not ignored. An optional field may be left out or `null`.

Its reply has the same `id`, `ok`, and either `result` or `error`:

```json
{"id":"p1","cmd":"pause"}
{"id":"p1","ok":true,"result":{"frame":812}}
{"id":"p2","cmd":"step","n":0}
{"id":"p2","ok":false,"error":{"code":"invalid_request","message":"field 'n' must be from 1 to 1000000"}}
```

- `code` is one of the [error codes](#error-codes); `message` is for people, and may change.
- `id` is `null` in an error whose request had no readable `id`.
- Each connection gets its replies in the order of its requests. A client needn't wait for a reply before sending the next request. `step`, `save_state` and `export_sram` are answered when they are done, and that connection's later requests wait until then; other connections' don't.
- Commands run between two frames, never during one.

### Frame numbers

`frame` counts the frames the game has run since it was loaded: 0 before the first. Loading a state doesn't change it, so it only ever goes up. Where a reply has a `frame` and nothing else is said about it, it is the last frame run.

## Commands

### `hello`

Opens the connection. `client`, optional, is a name for the instance's log.

```json
{"id":1,"cmd":"hello","protocol":1,"client":"my-bot"}
{"id":1,"ok":true,"result":{"protocol":1,"temui":"0.0.0","instance":{"version":1,"id":"l6tvho","name":"bot","pid":435726,"kind":"run","detached":true,"playable":false,"saves":null,"ending":false,"frame_limit":null,"protocol":1,"temui":"0.0.0","rom":"/roms/snes/Game.sfc","core":"Snes9x","system":"snes","started":1797989871,"socket":"/run/user/1000/temui/l6tvho.sock"},"commands":["hello","info","pause","resume","step","set_speed","set_input","save_state","load_state","list_states","delete_state","reset","export_sram","import_sram","memory","read_ram","write_ram","batch_ram","watch_ram","unwatch_ram","grab_frame","attach","set_viewer_fps","detach","kill","join","leave","set_mode","hold","panel","listen"]}}
```

| Result field | |
|---|---|
| `protocol` | The version spoken: 1. |
| `temui` | temui's version. |
| `instance` | The metadata: only what doesn't change while the instance runs, except `ending`. `kind` is `play`, `run` or `browser`; `playable` is true for a game that a person plays (`play`, the browser and `run --playable`); `saves` is the SRAM file it saves to, with links resolved, so two instances with the same one share their saves, or null if it saves none; `ending` is true once it writes its last saves; `name` is from `--name`; `frame_limit` is from `--frames`; `system` is null when temui can't tell; `started` is Unix time in seconds. |
| `commands` | The commands this instance takes. Check here for one that a later temui added. |

### `info`

What the instance runs, and how it is doing.

```json
{"id":2,"cmd":"info"}
{"id":2,"ok":true,"result":{"id":"l6tvho","name":"bot","pid":435726,"kind":"run","detached":true,"playable":false,"rom":"/roms/snes/Game.sfc","core":"Snes9x","system":"snes","frame":1500,"frame_limit":6000,"progress":0.25,"paused":false,"covered":false,"speed":"max","fps":2391.4,"uptime":0.63,"viewers":1,"you_attached":false,"persist":null,"spaces":[{"space":"save_ram","size":8192},{"space":"system_ram","size":131072},{"space":"rom","size":1048576},{"space":"bus","size":16777216}],"transports":["shm","inline"],"aspect_ratio":1.306122448979592,"core_fps":60.09881389744051}}
```

| Result field | |
|---|---|
| `playable` | Whether a person can play it: true for `play`, the browser and `run --playable`. |
| `frame_limit`, `progress` | `--frames N`, and how much of it has run, from 0 to 1. Null without one. |
| `paused` | |
| `covered` | Another screen (the browser, the controls, the state explorer) is over the game, or a client has a [`panel`](#panel) open, so it doesn't run. |
| `speed` | A multiple of the normal speed, or `"max"`: as fast as it can. |
| `fps` | Frames run per second, measured. |
| `uptime` | Seconds since the game started. |
| `viewers`, `you_attached` | How many connections are [attached](#attach), the asking one included, and whether it is one of them. |
| `persist` | The directory it saves to. Null for a headless run without `--persist`. |
| `spaces` | The [`memory`](#memory) spaces, with only their `space` and `size`. |
| `transports` | How it can hand out frames: `inline`, and `shm` unless the frame file couldn't be created. |
| `aspect_ratio` | How wide the picture is meant to be for its height. Null when the core doesn't say: its pixels are square then. It may change while the game runs. |
| `core_fps` | The frames per second that the core asks for: `speed` is relative to it. |

### `pause`

Also ends a [`step`](#step) under way. In `play` and the browser it also makes the game stay paused when the player returns to it.

```json
{"id":3,"cmd":"pause"}
{"id":3,"ok":true,"result":{"frame":1500}}
```

### `resume`

`invalid_state` while the game is covered.

```json
{"id":4,"cmd":"resume"}
{"id":4,"ok":true,"result":{"frame":1500}}
```

### `step`

Runs `n` frames (1 to 1,000,000) of a paused game, and replies when they have run. The game must be paused and not covered, or it is `invalid_state`.

```json
{"id":5,"cmd":"step","n":60}
{"id":5,"ok":true,"result":{"frame":1560}}
```

- They run as fast as they can, whatever the speed is set to.
- When a pause, a resume, another screen or the instance's end cuts it short, it is `invalid_state` with the last frame run in the error's `frame`.
- Steps from several clients run one after the other.
- With `--frames N` it stops at N, replies with that frame, and the instance ends.

### `set_speed`

Give either `speed`, a multiple from 0.001 to 1,000,000 or `"max"`, or `step`, which goes one `"faster"` or `"slower"` along 0.25, 0.5, 1, 2, 4, 8, max, as the `+` and `-` keys do. The result is the speed now set.

```json
{"id":6,"cmd":"set_speed","speed":"max"}
{"id":6,"ok":true,"result":{"speed":"max"}}
{"id":7,"cmd":"set_speed","step":"slower"}
{"id":7,"ok":true,"result":{"speed":8}}
```

### `set_input`

Sets which buttons a controller holds from a frame on, until that port's next input.

```json
{"id":8,"cmd":"set_input","port":0,"buttons":["right","a"],"frame":1600}
{"id":8,"ok":true,"result":{"frame":1600}}
{"id":9,"cmd":"set_input","port":0,"buttons":{"right":true,"a":false}}
{"id":9,"ok":true,"result":{"frame":1561}}
```

| Field | |
|---|---|
| `port` | The controller, 0 to 7. |
| `buttons` | All the buttons held: a list of names, or an object of name to true or false. The ones not named are up. Names: `b`, `y`, `select`, `start`, `up`, `down`, `left`, `right`, `a`, `x`, `l`, `r`, `l2`, `r2`, `l3`, `r3`. |
| `frame` | Optional: the first frame it is in effect for. Default: the next one run. |

- The result's `frame` is the first frame the input is in effect for.
- A frame that has run already is `frame_in_past`. Inputs may be sent in any order; one for the same port and frame replaces the earlier one.
- Up to 4096 inputs can wait for their frames; one more is `queue_full`.
- A button is down when anyone holds it: a script with `set_input`, a player's client with [`hold`](#hold), or the player of `play` and the browser.

### `save_state`

Saves the game's state, and replies when the file is written. Give one of:

| Field | |
|---|---|
| `slot` | 1 to 9, or `"quick"`. |
| `name` | A named state. |
| `path` | An absolute path. |

```json
{"id":10,"cmd":"save_state","slot":1}
{"id":10,"ok":true,"result":{"path":"/home/me/.local/share/temui/runs/bot/states/snes/Game/slot1.state","frame":1560}}
```

- Slots and names go to the instance's save directory, `persist` in [`info`](#info). A headless run without `--persist` has none: `no_save_dir`. A `path` always works.
- A core that can't save states is `unsupported`; a file that can't be written is `io_error`.

### `load_state`

Loads a state: the same fields as `save_state`, and the slot `"resume"`, written when a game ends.

```json
{"id":11,"cmd":"load_state","name":"before the boss"}
{"id":11,"ok":true,"result":{"path":"/home/me/.local/share/temui/runs/bot/states/snes/Game/named/before the boss.state","frame":1560}}
```

- `frame` is unchanged, and inputs waiting for later frames keep waiting.
- A headless run without `--persist` loads slots and names from the player's own save directory.
- In a paused game, `grab_frame` gives the loaded state's picture right away, still under the old frame number.
- A missing or unusable file is `io_error`.

### `list_states`

Lists the saved states, with the Unix time in seconds at which each was saved; null for a file that isn't a readable state.

```json
{"id":12,"cmd":"list_states"}
{"id":12,"ok":true,"result":{"slots":[{"slot":1,"time":1797989871},{"slot":"quick","time":1797990012}],"named":[{"name":"before the boss","time":1797989990}]}}
```

- `slots` has only those that aren't empty: 1 to 9, `"quick"` and `"resume"`. `named` comes newest first.
- They are the states that [`load_state`](#load_state) loads. A headless run without `--persist` lists the player's own.

### `delete_state`

Deletes a state, by `slot` (1 to 9, or `"quick"`) or by `name`. The file is kept beside it as `.bak`, replacing an earlier one.

```json
{"id":13,"cmd":"delete_state","name":"before the boss"}
{"id":13,"ok":true,"result":{"path":"/home/me/.local/share/temui/runs/bot/states/snes/Game/named/before the boss.state"}}
```

`io_error` when there is no such state; `no_save_dir` for a headless run without `--persist`, which can't delete the player's.

### `reset`

Presses the console's reset button. The game's SRAM is kept, and `frame` doesn't change.

```json
{"id":14,"cmd":"reset"}
{"id":14,"ok":true,"result":{"frame":1560}}
```

A paused game stays paused, and shows its old picture until the next frame: `step` to see the new one.

### `export_sram`

Writes the game's SRAM, its own save, to a file as raw bytes, and replies when it is written. `path` is an absolute path, with any file name, in a directory that exists.

```json
{"id":15,"cmd":"export_sram","path":"/home/me/backup.srm"}
{"id":15,"ok":false,"error":{"code":"exists","message":"/home/me/backup.srm exists already; send \"replace\": true to replace it"}}
{"id":16,"cmd":"export_sram","path":"/home/me/backup.srm","replace":true}
{"id":16,"ok":true,"result":{"path":"/home/me/backup.srm","frame":1560}}
```

- An existing file is `exists`, unless `replace` is true (default false).
- The game's normal save, `saves` in [`hello`](#hello)'s `instance`, needs no `replace`. The file that was there before this instance first wrote it is kept as `.bak`.
- It counts as saving by hand, so it can turn [automatic saving](#status) back on.
- It works in every instance, also in one that saves nothing by itself. `unsupported` for a game without SRAM; a file that can't be written is `io_error`.

### `import_sram`

Replaces the game's SRAM with a file's bytes, and resets the game. `path` is an absolute path. There is no way back, so export first.

```json
{"id":17,"cmd":"import_sram","path":"/home/me/backup.srm"}
{"id":17,"ok":true,"result":{"path":"/home/me/backup.srm","frame":1560,"file_size":8192,"sram_size":8192}}
```

- When `file_size` and `sram_size` differ, the file is probably from another game or core. As much as fits is used, and the rest of the SRAM is zero.
- The normal save isn't written by this, only later, as after any other change.
- `unsupported` for a game without SRAM; a missing, empty or unreadable file, or one over 16 MiB, is `io_error`.

### `memory`

Lists the memory spaces there are for this game.

```json
{"id":18,"cmd":"memory"}
{"id":18,"ok":true,"result":{"spaces":[{"space":"save_ram","size":8192},{"space":"system_ram","size":131072},{"space":"rom","size":1048576,"read_only":true},{"space":"bus","size":16777216,"source":"fallback","ranges":[{"start":0,"len":8192,"read_only":false},{"start":8257536,"len":131072,"read_only":false}]}]}}
```

| Space | `addr` is |
|---|---|
| `save_ram`, `rtc`, `system_ram`, `video_ram` | An offset in that memory, as the core hands it out. |
| `rom` | An offset in the ROM file. |
| `bus` | An address as the console's own CPU uses it, and as RAM maps and cheat lists write it: SNES `$7E0000`, NES `$0000`, Game Boy `$C000`. |

| Field | |
|---|---|
| `size` | The space's size in bytes. For `bus` it is the extent of its addresses, not how much is there: most of it is unmapped. |
| `read_only` | True for `rom`; absent when the space can be written. |
| `source` | Only for `bus`: `core` when the core describes its memory itself, `fallback` when temui uses its own [layout](#bus-layouts). |
| `ranges` | Only for `bus`: what is mapped, sorted by `start`. |

**`rom`** is the file as loaded, with any header it has (iNES, an SNES copier's) and without patches that a core applies itself. It is absent when the core opens the file itself and the file is larger than 64 MiB or can't be read.

**`bus`** is absent when the core doesn't describe its memory and temui has no layout for the system.

- Every byte of a listed range can be read, and written unless the range is `read_only`. The list isn't exhaustive: mirrors work too but aren't listed, and it is cut at 1024 ranges.
- An access may cross from one range into the next when no address between them is unmapped.
- **Banks don't follow the game.** Cores describe their memory once, when the game loads. Where the console switches banks (GBC `$D000`, switchable ROM on NES and Game Boy, Game Boy cartridge RAM), `bus` shows the bank the core gave then, not the one the CPU sees now. The other GBC work RAM banks have addresses of their own, below.
- I/O registers aren't there, unless the core lists them as memory. Reading never has the side effects it has on the console.

#### Bus layouts

The fallback, for cores that don't describe their memory (such as snes9x). It covers what the core hands out as `system_ram`, `save_ram` and `video_ram`; where the core gives less than a range holds, the rest is unmapped.

| System | Addresses | |
|---|---|---|
| SNES | `$7E0000`–`$7FFFFF` | `system_ram` |
| | `$0000`–`$1FFF` in banks `$00`–`$3F` and `$80`–`$BF` | Mirrors of its first 8 KiB |
| NES | `$0000`–`$07FF` | `system_ram`, mirrored up to `$1FFF` |
| | `$6000`–`$7FFF` | `save_ram`, its first 8 KiB |
| GB, GBC | `$8000`–`$9FFF` | `video_ram`, bank 0 |
| | `$A000`–`$BFFF` | `save_ram`, bank 0 |
| | `$C000`–`$DFFF` | `system_ram`, its first 8 KiB, mirrored at `$E000`–`$FDFF` |
| GBC | `$10000`–`$15FFF` | `system_ram`, banks 2 to 7. Not real bus addresses, but where Game Boy cores put them. |

SNES cartridge ROM and RAM aren't on it, as their place depends on the cartridge: use `rom` and `save_ram`.

### `read_ram`

Reads `len` bytes (at most 1 MiB) at `addr` of a [space](#memory). `data` is base64 (the standard alphabet, padded).

```json
{"id":19,"cmd":"read_ram","space":"bus","addr":8257552,"len":4}
{"id":19,"ok":true,"result":{"frame":1560,"data":"AAH/EA=="}}
```

A space that isn't listed is `unsupported`. Reaching past the end of one is `out_of_range`, except on `bus`, where any address with nothing behind it is `unmapped`; the message names the first.

### `write_ram`

Writes `data` (base64, at most 1 MiB of bytes) at `addr` of a space. The next frame sees it. Errors as `read_ram`, and `read_only` for `rom` and the read-only parts of `bus`; nothing is written then.

```json
{"id":20,"cmd":"write_ram","space":"system_ram","addr":16,"data":"/w=="}
{"id":20,"ok":true,"result":{"frame":1560}}
{"id":21,"cmd":"write_ram","space":"rom","addr":16,"data":"/w=="}
{"id":21,"ok":false,"error":{"code":"read_only","message":"rom is read-only at 0x10"}}
```

### `batch_ram`

Compares, reads and writes several places at once, between the same two frames. A client that reads, decides and then writes with separate commands can be overtaken by frames in between; this can't.

| Field | |
|---|---|
| `expect` | Optional: a list of `space`, `addr` and `data`. Unless all of these bytes are there, nothing is read or written. |
| `reads` | Optional: a list of `space`, `addr` and `len`, as in `read_ram`. |
| `writes` | Optional: a list of `space`, `addr` and `data`, as in `write_ram`. |

```json
{"id":22,"cmd":"batch_ram","expect":[{"space":"bus","addr":8257536,"data":"AQ=="}],"reads":[{"space":"save_ram","addr":0,"len":2}],"writes":[{"space":"bus","addr":8257540,"data":"/w=="}]}
{"id":22,"ok":true,"result":{"frame":1560,"matched":true,"data":["AAE="]}}
{"id":23,"cmd":"batch_ram","expect":[{"space":"bus","addr":8257536,"data":"Ag=="}],"writes":[{"space":"bus","addr":8257540,"data":"/w=="}]}
{"id":23,"ok":true,"result":{"frame":1560,"matched":false}}
```

- `matched` is false when an expected byte differs. That isn't an error; there is no `data` then.
- `data` has one entry for each of `reads`, with the values from before the writes. The writes are made in order.
- At least one entry is needed, and at most 256 in the three lists together, with at most 1 MiB of bytes; otherwise it is `invalid_request`.
- Any entry that `read_ram` or `write_ram` would refuse refuses the whole command, with the same code. The message starts with the entry, such as `'writes'[2]`, counted from 0. Nothing is written then.

### `watch_ram`

Sends the bytes of chosen places to this connection after every frame the game runs, as [`ram` events](#ram), without further requests. It needs neither [`attach`](#attach) nor shared memory, and a watching connection isn't a viewer: it isn't in `viewers`, and doesn't keep others from a [`kill`](#kill). It gets the [`exit` event](#exit) too.

| Field | |
|---|---|
| `reads` | A list of `space`, `addr` and `len`, as in `read_ram`: 1 to 256 entries of at least 1 byte, at most 64 KiB in all. |
| `on_change` | Optional, default false: send an event only when a byte differs from the last values sent. |

```json
{"id":24,"cmd":"watch_ram","reads":[{"space":"bus","addr":8257536,"len":2},{"space":"save_ram","addr":0,"len":4}]}
{"id":24,"ok":true,"result":{"frame":1560,"data":["AAE=","AAAAAA=="]}}
```

- The result has the values as they are now, one for each of `reads`. Every frame after it has its event, at any speed.
- The events of a [`step`](#step)'s frames come before the `step`'s reply on the same connection.
- An entry that `read_ram` would refuse refuses the command, with the same code. The message starts with the entry, such as `'reads'[2]`, counted from 0. An earlier watch goes on then.
- A connection has one watch: another `watch_ram` replaces it. It ends with [`unwatch_ram`](#unwatch_ram), and when the client disconnects or shuts down its sending side.
- Only frames send events. After a loaded state, a reset or a write, the next frame's event has the new values; **while the game is paused, read again** when you need the current ones.

**A client that doesn't keep up misses events; it never slows the game down.** While more than 1 MiB of `ram` events waits for a client, further ones are dropped, and `skipped` in the next one says how many. Other replies don't count towards that, and a client isn't disconnected for `ram` events. One that must not miss any, however fast the game runs, pauses it and uses `step` with an `n` of 1, reading each event before the next `step`.

### `unwatch_ram`

Ends the watch. `skipped` is how many events were dropped since the last one sent, usually 0. Without a watch it does nothing.

```json
{"id":25,"cmd":"unwatch_ram"}
{"id":25,"ok":true,"result":{"frame":1560,"skipped":0}}
```

### `grab_frame`

The last frame the game showed, as RGB24: three bytes a pixel, rows from the top, no padding. `transport` is `"shm"` (the default) or `"inline"`.

- `shm` puts it into the [shared-memory frame file](#the-shared-memory-frame-file) and says where: `slot` and `seq`.
- `inline` puts it into the reply, as base64 in `data`. That needs no shared memory, but costs far more. A frame too big for a reply line is `unsupported`.

```json
{"id":26,"cmd":"grab_frame"}
{"id":26,"ok":true,"result":{"transport":"shm","frame":1560,"width":256,"height":224,"slot":0,"seq":2}}
{"id":27,"cmd":"grab_frame","transport":"inline"}
{"id":27,"ok":true,"result":{"transport":"inline","frame":1560,"width":2,"height":1,"data":"/wAAAP8A"}}
```

Before the first frame it is `invalid_state`. `shm` is `unsupported` when `info`'s `transports` doesn't have it.

### `attach`

Makes the connection a *viewer*: it gets a [`frame` event](#frame) when the game shows a new frame, at most `fps` times a second (0.001 to 240), and an [`exit` event](#exit) when the instance ends. The first event comes right away with the current picture, if there is one, so a paused game can be shown too. Attaching again changes the rate.

```json
{"id":28,"cmd":"attach","fps":60}
{"id":28,"ok":true,"result":{"fps":60,"viewers":1}}
```

`viewers` counts all attached connections, this one included. Viewers don't slow the game down: each has its own rate, and one that is behind gets the newest frame, not all it missed. A rate of at least 99 % of the game's current one (`core_fps` times the speed) gets every frame, so 60 is enough for a game at 60.1; a lower one, or a game at `max` speed, gets the newest frame when it is due. `unsupported` when there is no shared memory.

### `set_viewer_fps`

Changes the rate of an attached connection; `invalid_state` for one that isn't.

```json
{"id":29,"cmd":"set_viewer_fps","fps":10}
{"id":29,"ok":true,"result":{"fps":10,"viewers":1}}
```

### `detach`

Ends the events. `viewers` is how many are left.

```json
{"id":30,"cmd":"detach"}
{"id":30,"ok":true,"result":{"viewers":0}}
```

### `kill`

Ends the instance as a normal exit does, saving what it saves then. In the browser it closes the game, and the browser stays open.

```json
{"id":31,"cmd":"kill"}
{"id":31,"ok":false,"error":{"code":"in_use","message":"1 other client is watching it; send \"force\": true to end it anyway","viewers":1}}
{"id":32,"cmd":"kill","force":true}
{"id":32,"ok":true,"result":{"frame":1560}}
```

While other connections are attached or have [joined](#join) it is `in_use`, with their number in the error's `viewers`, unless `force` is true. **A script that owns its instance should always send `force`**, or a person who happens to be watching keeps it from cleaning up. Without `force` it is for tools that let a person end something others may be looking at.

The reply comes before the end. The connection closes once the instance has saved and removed its files.

### `join`

Makes the connection a **client**: a person's view of the game, not just a script's. The commands from here on are for programs that let someone play. Scripts don't need them: a connection that hasn't joined can use everything above, and joining changes nothing about those commands.

```json
{"id":33,"cmd":"join"}
{"id":33,"ok":true,"result":{"mode":"game","paused":false,"clients":1,"aspect_ratio":1.306122448979592,"core_fps":60.09881389744051}}
```

| Field | |
|---|---|
| `can_play` | Optional, default true. False for a client that can't tell when a key is released: it may watch and open panels, but not `hold` or `set_mode`. |

| Result field | |
|---|---|
| `mode` | `"game"` or `"tui"`: the session's mode, one for all its clients. Null in a watch-only instance (`playable` is false in [`info`](#info)). |
| `paused` | |
| `clients` | How many have joined, this one included. |
| `aspect_ratio`, `core_fps` | As in [`info`](#info). |

- From then on it gets [`status` events](#status), the first one right after this reply, and the [`exit` event](#exit).
- Joining changes neither the pause nor the mode. Joining again only changes `can_play`.
- It doesn't send frames: use [`attach`](#attach) for that.
- `invalid_state` once the last client has ended the instance; `unsupported` for a game that runs in its player's own terminal (`play` and the browser).
- **A connection that ends without `leave`,** however it does, leaves without `end`: its buttons are released, its panel closes, and the game goes on.

### `leave`

Stops being a client. With `end` true (default false), the instance ends if this was its last client, as after a `kill`, with the exit reason `quit`. The instance decides that, as it alone knows who is there: `ended` says what it did, and `clients` how many are left.

```json
{"id":34,"cmd":"leave","end":true}
{"id":34,"ok":true,"result":{"ended":false,"clients":1}}
```

- When `ended` is true, the instance goes on to save, sends the [`exit` event](#exit) and closes the connection. Wait for that to know that everything is saved.
- `invalid_state` for a connection that hasn't joined.

### `set_mode`

Switches between game mode, in which clients hold buttons, and TUI mode, which pauses the game. The mode is the same for all clients.

```json
{"id":35,"cmd":"set_mode","mode":"tui","stay_paused":true}
{"id":35,"ok":true,"result":{"mode":"tui","paused":true}}
```

| Field | |
|---|---|
| `mode` | `"game"` or `"tui"`. |
| `stay_paused` | Optional, only with `"tui"`: whether the game stays paused when it returns to game mode. Without it, a game that TUI mode paused resumes then, and one that was paused before doesn't. |

- A switch releases the buttons of all clients.
- [`pause`](#pause) and [`resume`](#resume) act at once in either mode. A `pause` lasts into game mode; after a `resume` in TUI mode there is no pause to keep, so `stay_paused` is `invalid_state`.
- `invalid_state` for a connection that hasn't joined or joined with `can_play` false, and in a watch-only instance.

### `hold`

Sets which buttons this client holds, from the next frame on, until its next `hold` for that port. `port` and `buttons` are those of [`set_input`](#set_input), and `frame` is the first frame it is in effect for.

```json
{"id":36,"cmd":"hold","port":0,"buttons":["right","a"]}
{"id":36,"ok":true,"result":{"frame":1561}}
```

- It doesn't replace what other clients hold or a script has set with `set_input`: a button is down while anyone holds it.
- The buttons are released when the mode changes, when this client opens a panel, and when it leaves or its connection ends.
- `invalid_state` in TUI mode, and in the cases listed for `set_mode`.

### `panel`

Says that this client has opened a screen over the game (a browser, the controls), or closed it. While any client has one open the game is paused and `covered`: it refuses `resume` and `step`. When the last one closes, the game goes on unless something else paused it.

```json
{"id":37,"cmd":"panel","open":true}
{"id":37,"ok":true,"result":{"open":true,"paused":true}}
```

`invalid_state` for a connection that hasn't joined. A watch-only instance isn't paused by it.

### `listen`

Says whether this client plays the sound. The instance has no sound device of its own: it sends the core's samples, as [`audio` events](#audio), to one client at a time.

```json
{"id":38,"cmd":"listen","on":true}
{"id":38,"ok":true,"result":{"on":true,"sample_rate":32040.5}}
```

`sample_rate` is the core's, in Hz and not always whole. It is null if the core has none that can be used.

- Of the clients that listen, the one that joined last gets the sound. When it leaves, stops listening or is gone, the one before it does. `sound` in [`status`](#status) says who has it.
- `invalid_state` for a connection that hasn't joined; `unsupported` for `"on": true` without a usable sample rate.
- **A client that doesn't keep up loses sound; it never slows the game down.** While more than about 250 ms of sound waits for it, further events are dropped, and it isn't disconnected for them.

## Events

Lines with an `event` and no `id`, sent between replies: `frame` to [attached](#attach) connections, `audio` to the client that [has the sound](#listen), `ram` to those with a [watch](#watch_ram), `status` to clients that have [joined](#join), and `exit` to all of these.

### `frame`

The game shows a new frame, and it is in shared memory. The event is sent as soon as the frame has run, before the reply to a `step` that ran it. The fields are those of `grab_frame`'s `shm` result.

```json
{"event":"frame","transport":"shm","frame":1561,"width":256,"height":224,"slot":1,"seq":2}
```

### `audio`

The sound of the frames that have just run, after their `frame` event. It comes only while the game runs at speed 1, not for the frames of a `step`.

```json
{"event":"audio","frame":1561,"position":833560,"sample_rate":32040.5,"data":"AAAAAAEAAQACAAIA"}
```

| Field | |
|---|---|
| `frame` | The last frame whose sound it holds. Usually the only one, but a game that catches up sends the sound of several frames together. |
| `position` | How many samples the core had made before these, since the instance started, sent or not. If it isn't the last event's `position` plus its samples, some are missing: they were dropped, or the game ran at another speed or by `step`. |
| `sample_rate` | As in [`listen`](#listen). |
| `data` | The samples as the core made them, in base64: 16-bit signed little-endian, left and right in turn, so a sample is 4 bytes. |

### `ram`

The watched bytes right after a frame, all from that same frame.

```json
{"event":"ram","frame":1561,"skipped":0,"data":["AQE=","AAAAAA=="]}
{"event":"ram","frame":1575,"skipped":13,"data":["AgE=",null]}
```

| Field | |
|---|---|
| `frame` | The frame that has just run. |
| `skipped` | How many events were dropped between the last one sent and this one, because the client was [behind](#watch_ram). It counts those of a watch that this one replaced too. |
| `data` | One entry for each of `reads`, in base64; null for a place that can't be read any more. |

- When events were dropped and no frame follows, because the game is paused or ends, one more event comes as soon as there is room: with the last frame's number, the values as they are then, and `skipped`, which counts that frame's own event too. It may come after the reply to the `step` that ran the frames, and it comes before `exit`.
- With `on_change`, the first event after dropped ones is sent even if the values equal the last ones sent, and until then every frame counts as dropped.

### `status`

How the session is doing, for a [client](#join) to show. It always has every field. One comes right after joining, then one for every change. When only `stats` changes, they come at most 4 times a second. A client that is slow to read gets the newest one, not all it missed.

```json
{"event":"status","mode":"tui","paused":true,"paused_by":"mode","speed":1,"aspect_ratio":1.306122448979592,"core_fps":60.09881389744051,"clients":2,"panel_elsewhere":false,"sound":null,"saving":{"sram":true,"state":true,"off":null},"notice":"Saved slot 3","stats":{"frame":1561,"fps":60.1,"rebases":0}}
```

| Field | |
|---|---|
| `mode`, `clients`, `aspect_ratio`, `core_fps` | As in [`join`](#join). |
| `paused`, `paused_by` | Null unless paused: `"panel"` while a client has a [`panel`](#panel) open, `"mode"` when TUI mode paused it and game mode will resume it, and `"pause"` when it stays paused until someone resumes it. |
| `speed` | As in [`info`](#info). |
| `panel_elsewhere` | Another client has a panel open. |
| `sound` | Which client gets the sound: `"here"` for this one, `"elsewhere"`, or null for none. |
| `saving` | What is saved without being asked: `sram`, the game's own save (null for a game that has none), and `state`, the progress when the game ends. Null for an instance that saves nothing. `off` says why a [playable](#join) instance saves neither at the moment, or is null: `"detached"`, nobody has joined; `"other_session"`, another instance saves to the same files; `"files_changed"`, the files aren't the ones this instance last read or wrote. The last two stay until someone saves by hand, with `save_state` or `export_sram`, while no other such instance is left. |
| `notice` | A message for people about something that has just happened, sent once. Usually null. |
| `stats` | `frame`, the last frame run; `fps`, as in `info`; and `rebases`, how often the game fell so far behind its speed that it gave up catching up. |

### `exit`

The last line before the instance closes the connection. It comes once everything is saved. A connection that closes without one means that the instance crashed or was killed by the system.

```json
{"event":"exit","reason":"frame_limit","frame":6000}
```

| `reason` | |
|---|---|
| `frame_limit` | `--frames N` has run. |
| `kill` | A `kill` command. |
| `signal` | Ctrl-C, SIGTERM, a closed terminal. |
| `quit` | The player quit or closed the game. |
| `error` | Something failed; the instance's log says what. |

## Error codes

| Code | |
|---|---|
| `handshake_required` | The first request must be `hello`. |
| `unsupported_protocol` | Another version than the instance's; `supported` lists its own. Closes the connection. |
| `invalid_json` | The line isn't JSON, or not UTF-8. |
| `invalid_request` | A field is missing, unknown, given twice, or has a wrong value. |
| `unknown_command` | |
| `invalid_state` | Not now: a `step` while the game runs, a `resume` while it is covered. A `step` that was cut short has `frame`. |
| `frame_in_past` | An input for a frame that has run. |
| `queue_full` | Too many inputs waiting. |
| `out_of_range` | Past the end of a memory space. |
| `unmapped` | Nothing is at that `bus` address. |
| `read_only` | A write to `rom`, or to a read-only part of `bus`. |
| `unsupported` | The core or the instance can't do it: no such memory space, no save states, no shared memory. |
| `io_error` | A file couldn't be read or written. |
| `too_many_clients` | Sent on connecting, with a null `id`. Closes the connection. |
| `line_too_long` | Closes the connection. |
| `in_use` | A `kill` while others watch; `viewers` says how many. |
| `no_save_dir` | A slot or name in a run without `--persist`. |
| `exists` | An `export_sram` to a file that is there already, without `replace`. |

## Compatibility

`protocol` is one whole number, and an instance speaks exactly one. Within a version, temui only ever adds: commands, optional request fields, fields in replies and events, events, error codes, memory spaces. So a client must

- ignore fields and events it doesn't know,
- take an error code it doesn't know as a plain failure,
- skip memory spaces it doesn't know, and not assume that a whole space can be read: `bus` is mostly unmapped,
- look in `hello`'s `commands` before relying on a command that wasn't there from the start.

An instance is strict instead: a command or field it doesn't know is an error, so a typo, or something only a newer temui has, is never silently ignored. Anything that would break a client that keeps to these rules gets a new version number.

## The shared-memory frame file

`<id>.frame` in the runtime directory, for clients to map read-only and shared. It holds the two last frames handed out, one in each *slot*. All numbers are little-endian and unsigned.

| Offset | Size | Header |
|---|---|---|
| 0 | 8 | `TEMUIFRM` |
| 8 | 4 | Layout version: 1 |
| 12 | 4 | Number of slots: 2 |
| 16 | 4 | Widest frame there is room for |
| 20 | 4 | Highest frame there is room for |
| 24 | 8 | File size: how much to map |
| 32 | 32 | Reserved |

Slot 0's header is at offset 64, slot 1's at 96:

| Offset | Size | Slot header |
|---|---|---|
| 0 | 8 | `seq`: 0 when never written, odd while being written |
| 8 | 8 | Frame number |
| 16 | 8 | Where the pixels start, from the start of the file |
| 24 | 4 | Width |
| 28 | 4 | Height |

The pixels are RGB24: `width * height * 3` bytes, rows from the top, no padding.

To read the frame that a reply or event put in `slot` as `seq`:

1. Load the slot's `seq` (acquire). If it isn't the one you were given, the frame is gone.
2. Load the file size from the header. If it isn't what you mapped, map the file again: it grows when a frame doesn't fit.
3. Read the slot's offset, width and height, check that the pixels lie within the mapping, and copy them.
4. After an acquire fence, load `seq` again. If it has changed, the copy may be a mix of two frames: throw it away.

A frame that is gone or torn was overwritten by a newer one: grab again, or wait for the next event. The slots take turns, so a frame is overwritten when the second one after it is handed out, to any client.

The file is deleted when the instance ends. A mapping made before that stays valid.

## A session with socat and jq

Recorded on Linux with temui's test core, which counts its frames in the first four bytes of its save RAM. `ask` sends the handshake and then its input, and prints the replies.

```console
$ id=$(temui run --headless --detach --paused --rom testcore.rom --core ./temui_test_libretro.so)
$ sock=$(jq -r .socket "$XDG_RUNTIME_DIR/temui/$id.json")
$ ask() { { echo '{"id":0,"cmd":"hello","protocol":1}'; cat; } | socat -t 60 - "UNIX-CONNECT:$sock" | tail -n +2; }
$ echo '{"id":1,"cmd":"info"}' | ask | jq -c '.result | {frame, paused, speed, spaces}'
{"frame":0,"paused":true,"speed":"max","spaces":[{"space":"save_ram","size":8192},{"space":"system_ram","size":2048},{"space":"rom","size":72}]}
```

`-t 60` is how long socat waits for replies after its input has ended; make it longer than the longest `step`.

Buttons held from frame 10 to 19, 60 frames, and a look at the memory:

```console
$ ask <<'END'
{"id":1,"cmd":"set_input","port":0,"buttons":["right","a"],"frame":10}
{"id":2,"cmd":"set_input","port":0,"buttons":[],"frame":20}
{"id":3,"cmd":"step","n":60}
{"id":4,"cmd":"read_ram","space":"save_ram","addr":0,"len":4}
{"id":5,"cmd":"set_input","port":0,"buttons":[],"frame":60}
END
{"id":1,"ok":true,"result":{"frame":10}}
{"id":2,"ok":true,"result":{"frame":20}}
{"id":3,"ok":true,"result":{"frame":60}}
{"id":4,"ok":true,"result":{"frame":60,"data":"PAAAAA=="}}
{"id":5,"ok":false,"error":{"code":"frame_in_past","message":"frame 60 isn't ahead: the last frame run is 60"}}
$ echo '{"id":1,"cmd":"read_ram","space":"save_ram","addr":0,"len":4}' | ask | jq -r .result.data | base64 -d | od -An -tu4
         60
```

A frame as an image, the same one `temui ctl` writes:

```console
$ echo '{"id":1,"cmd":"grab_frame","transport":"inline"}' | ask > grab.json
$ { jq -r '.result | "P6\n\(.width) \(.height)\n255"' grab.json; jq -r .result.data grab.json | base64 -d; } > frame.ppm
$ temui ctl "$id" grab-frame --out same.ppm
frame 60, 256x224: same.ppm
$ cmp frame.ppm same.ppm && echo same
same
```

Watching it, and ending it. The `sleep`s keep the sending side open, or the connection would stop being a viewer:

```console
$ { echo '{"id":1,"cmd":"attach","fps":5}'; echo '{"id":2,"cmd":"step","n":1}'; sleep 1; echo '{"id":3,"cmd":"kill","force":true}'; sleep 1; } | ask
{"id":1,"ok":true,"result":{"fps":5,"viewers":1}}
{"event":"frame","transport":"shm","frame":61,"width":256,"height":224,"slot":1,"seq":2}
{"id":2,"ok":true,"result":{"frame":61}}
{"id":3,"ok":true,"result":{"frame":61}}
{"event":"exit","reason":"kill","frame":61}
```

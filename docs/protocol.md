# The control protocol, version 1

Every running game (`temui play`, `temui run --headless`, and the browser while a game is loaded) is an *instance*: it listens on a Unix domain socket, on Windows too, and takes commands as lines of JSON. Scripts can pause it, step it, press buttons at exact frames, save and load states, read and write memory, and fetch frames. Decisions D5 and D6 in [decisions.md](decisions.md) say why it works this way.

`temui ctl` has a subcommand for every command here, and `temui ctl <instance> raw` sends lines as they are, for when nothing else can open the socket.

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
| `<id>.json` | Metadata: the `instance` object of the [handshake](#handshake), `socket` included. Written once the socket listens. |
| `<id>.sock` | The socket. |
| `<id>.frame` | The [shared-memory frame file](#the-shared-memory-frame-file). |
| `<id>.lock` | Locked for as long as the instance lives. |

An instance that crashed leaves its files behind until the next `temui ls`, `temui ctl` or instance start removes them. So a `<id>.json` may name a socket that nobody listens on; run `temui ls` first, or treat a refused connection as a dead instance.

## Framing

Both ways, one JSON object per line, in UTF-8, ended by `\n`.

- A request line is at most 4 MiB. A longer one gets `line_too_long`, and the instance closes the connection.
- Reply lines can be longer than that, up to 8 MiB.
- A client that doesn't read is disconnected once 8 MiB of output are waiting for it. It never slows the game down.
- Up to 16 clients can be connected at once. One more gets `too_many_clients`, and is disconnected.
- A client may shut down its sending side and still read: it gets the replies to everything it sent, then the connection closes. It stops being a [viewer](#attach) at that moment, though, so keep the sending side open to receive events.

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
- Each connection gets its replies in the order of its requests. A client needn't wait for a reply before sending the next request. `step` and `save_state` are answered when they are done, and that connection's later requests wait until then; other connections' don't.
- Commands run between two frames, never during one.

### Frame numbers

`frame` counts the frames the game has run since it was loaded: 0 before the first. Loading a state doesn't change it, so it only ever goes up. Where a reply has a `frame` and nothing else is said about it, it is the last frame run.

## Commands

### `hello`

Opens the connection. `client`, optional, is a name for the instance's log.

```json
{"id":1,"cmd":"hello","protocol":1,"client":"my-bot"}
{"id":1,"ok":true,"result":{"protocol":1,"temui":"0.0.0","instance":{"version":1,"id":"l6tvho","name":"bot","pid":435726,"kind":"run","detached":true,"frame_limit":null,"protocol":1,"temui":"0.0.0","rom":"/roms/snes/Game.sfc","core":"Snes9x","system":"snes","started":1797989871,"socket":"/run/user/1000/temui/l6tvho.sock"},"commands":["hello","info","pause","resume","step","set_speed","set_input","save_state","load_state","memory","read_ram","write_ram","grab_frame","attach","set_viewer_fps","detach","kill"]}}
```

| Result field | |
|---|---|
| `protocol` | The version spoken: 1. |
| `temui` | temui's version. |
| `instance` | The metadata: only what doesn't change while the instance runs. `kind` is `play`, `run` or `browser`; `name` is from `--name`; `frame_limit` is from `--frames`; `system` is null when temui can't tell; `started` is Unix time in seconds. |
| `commands` | The commands this instance takes. Check here for one that a later temui added. |

### `info`

What the instance runs, and how it is doing.

```json
{"id":2,"cmd":"info"}
{"id":2,"ok":true,"result":{"id":"l6tvho","name":"bot","pid":435726,"kind":"run","detached":true,"rom":"/roms/snes/Game.sfc","core":"Snes9x","system":"snes","frame":1500,"frame_limit":6000,"progress":0.25,"paused":false,"covered":false,"speed":"max","fps":2391.4,"uptime":0.63,"viewers":1,"you_attached":false,"persist":null,"spaces":[{"space":"save_ram","size":8192},{"space":"system_ram","size":131072}],"transports":["shm","inline"]}}
```

| Result field | |
|---|---|
| `frame_limit`, `progress` | `--frames N`, and how much of it has run, from 0 to 1. Null without one. |
| `paused` | |
| `covered` | Another screen (the browser, the controls, the state explorer) is over the game, so it doesn't run. |
| `speed` | A multiple of the normal speed, or `"max"`: as fast as it can. |
| `fps` | Frames run per second, measured. |
| `uptime` | Seconds since the game started. |
| `viewers`, `you_attached` | How many connections are [attached](#attach), the asking one included, and whether it is one of them. |
| `persist` | The directory it saves to. Null for a headless run without `--persist`. |
| `spaces` | As [`memory`](#memory). |
| `transports` | How it can hand out frames: `inline`, and `shm` unless the frame file couldn't be created. |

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
- In `play` and the browser, a button is down when either the player or a client holds it.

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

### `memory`

Lists the memory spaces the core gives access to, by their size in bytes. The ones there can be are `save_ram`, `rtc`, `system_ram` and `video_ram`.

```json
{"id":12,"cmd":"memory"}
{"id":12,"ok":true,"result":{"spaces":[{"space":"save_ram","size":8192},{"space":"system_ram","size":131072}]}}
```

### `read_ram`

Reads `len` bytes (at most 1 MiB) at the offset `addr` of a space. `data` is base64 (the standard alphabet, padded).

```json
{"id":13,"cmd":"read_ram","space":"system_ram","addr":16,"len":4}
{"id":13,"ok":true,"result":{"frame":1560,"data":"AAH/EA=="}}
```

A space that isn't listed is `unsupported`; reaching past the end of one is `out_of_range`.

### `write_ram`

Writes `data` (base64, at most 1 MiB of bytes) at the offset `addr` of a space. The next frame sees it. Errors as `read_ram`; nothing is written then.

```json
{"id":14,"cmd":"write_ram","space":"system_ram","addr":16,"data":"/w=="}
{"id":14,"ok":true,"result":{"frame":1560}}
```

### `grab_frame`

The last frame the game showed, as RGB24: three bytes a pixel, rows from the top, no padding. `transport` is `"shm"` (the default) or `"inline"`.

- `shm` puts it into the [shared-memory frame file](#the-shared-memory-frame-file) and says where: `slot` and `seq`.
- `inline` puts it into the reply, as base64 in `data`. That needs no shared memory, but costs far more. A frame too big for a reply line is `unsupported`.

```json
{"id":15,"cmd":"grab_frame"}
{"id":15,"ok":true,"result":{"transport":"shm","frame":1560,"width":256,"height":224,"slot":0,"seq":2}}
{"id":16,"cmd":"grab_frame","transport":"inline"}
{"id":16,"ok":true,"result":{"transport":"inline","frame":1560,"width":2,"height":1,"data":"/wAAAP8A"}}
```

Before the first frame it is `invalid_state`. `shm` is `unsupported` when `info`'s `transports` doesn't have it.

### `attach`

Makes the connection a *viewer*: it gets a [`frame` event](#frame) when the game shows a new frame, at most `fps` times a second (0.001 to 240), and an [`exit` event](#exit) when the instance ends. Attaching again changes the rate.

```json
{"id":17,"cmd":"attach","fps":60}
{"id":17,"ok":true,"result":{"fps":60,"viewers":1}}
```

`viewers` counts all attached connections, this one included. Viewers don't slow the game down: each has its own rate, and one that is behind gets the newest frame, not all it missed. `unsupported` when there is no shared memory.

### `set_viewer_fps`

Changes the rate of an attached connection; `invalid_state` for one that isn't.

```json
{"id":18,"cmd":"set_viewer_fps","fps":10}
{"id":18,"ok":true,"result":{"fps":10,"viewers":1}}
```

### `detach`

Ends the events. `viewers` is how many are left.

```json
{"id":19,"cmd":"detach"}
{"id":19,"ok":true,"result":{"viewers":0}}
```

### `kill`

Ends the instance as a normal exit does, saving what it saves then. In the browser it closes the game, and the browser stays open.

```json
{"id":20,"cmd":"kill"}
{"id":20,"ok":false,"error":{"code":"in_use","message":"1 other client is watching it; send \"force\": true to end it anyway","viewers":1}}
{"id":21,"cmd":"kill","force":true}
{"id":21,"ok":true,"result":{"frame":1560}}
```

While other connections are attached it is `in_use`, with their number in the error's `viewers`, unless `force` is true. **A script that owns its instance should always send `force`**, or a person who happens to be watching keeps it from cleaning up. Without `force` it is for tools that let a person end something others may be looking at.

The reply comes before the end. The connection closes once the instance has saved and removed its files.

## Events

Lines with an `event` and no `id`, sent only to [attached](#attach) connections, between replies.

### `frame`

The game shows a new frame, and it is in shared memory: the fields are those of `grab_frame`'s `shm` result.

```json
{"event":"frame","transport":"shm","frame":1561,"width":256,"height":224,"slot":1,"seq":2}
```

### `exit`

The last line before the instance closes the connection. A connection that closes without one means that the instance crashed or was killed by the system.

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
| `unsupported` | The core or the instance can't do it: no such memory space, no save states, no shared memory. |
| `io_error` | A file couldn't be read or written. |
| `too_many_clients` | Sent on connecting, with a null `id`. Closes the connection. |
| `line_too_long` | Closes the connection. |
| `in_use` | A `kill` while others watch; `viewers` says how many. |
| `no_save_dir` | A slot or name in a run without `--persist`. |

## Compatibility

`protocol` is one whole number, and an instance speaks exactly one. Within a version, temui only ever adds: commands, optional request fields, fields in replies and events, events, error codes, memory spaces. So a client must

- ignore fields and events it doesn't know,
- take an error code it doesn't know as a plain failure,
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
{"frame":0,"paused":true,"speed":"max","spaces":[{"space":"save_ram","size":8192},{"space":"system_ram","size":2048}]}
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
{"id":2,"ok":true,"result":{"frame":61}}
{"event":"frame","transport":"shm","frame":61,"width":256,"height":224,"slot":1,"seq":2}
{"id":3,"ok":true,"result":{"frame":61}}
{"event":"exit","reason":"kill","frame":61}
```

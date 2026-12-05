# miniaudio.h (vendored)

Audio playback (D10): miniaudio opens the system's default output device and
resamples the core's audio to its rate. It loads each OS audio backend (Core
Audio, WASAPI, PulseAudio, ALSA, …) at run time, so it adds no link-time
dependencies. `src/audio/ma_shim.c` compiles the implementation and exposes the
small C ABI temui uses, so Zig never translates the whole header.

Dual-licensed public domain (Unlicense) / MIT-0 (see [LICENSE](LICENSE)).

| | |
|---|---|
| Upstream | https://github.com/mackron/miniaudio |
| Path | `miniaudio.h` (0.11.26) |
| Tag | `0.11.26`, commit `877ea4a7c2601c7b0f2a44e83dfac42e6470fea6` (2026-10-31) |
| Fetched | 2026-12-04 |
| SHA-256 | `6b376c7fbb1352ba1e0e432ab66069b335ea9405e45cb6c30b97ef0f3c9c3e0e` |

The file is unmodified.

## Build options

`ma_shim.c` defines these before including the implementation. temui only plays
raw PCM through a device and its resampler, so everything above that layer is
left out, which also keeps the compiled code (and its attack surface) small:

| Option | Why |
|---|---|
| `MA_NO_DECODING`, `MA_NO_ENCODING` | No audio files are read or written (also drops the bundled WAV/FLAC/MP3 codecs). |
| `MA_NO_GENERATION` | No waveform or noise generators. |
| `MA_NO_RESOURCE_MANAGER` | No asynchronous file loading. |
| `MA_NO_NODE_GRAPH`, `MA_NO_ENGINE` | No mixing graph or high-level engine. |
| `MA_NO_NULL` | No null backend. It is last in the default list, so without this a machine with no audio device would "open" a silent fake one; with it, opening fails and temui falls back to wall-clock pacing with the reason logged. |

Runtime linking (the default) stays on: backends are `dlopen`ed /
`LoadLibrary`ed, never linked (`MA_NO_RUNTIME_LINKING` is not set).

macOS targets need the macOS SDK's headers to compile Core Audio's backend,
even though the frameworks are loaded at run time, so they build only on a
macOS host (see `build.zig`).

## Updating

```sh
TAG=0.11.26   # the new release tag
curl -fsSL "https://raw.githubusercontent.com/mackron/miniaudio/$TAG/miniaudio.h" \
  -o vendor/miniaudio/miniaudio.h
curl -fsSL "https://raw.githubusercontent.com/mackron/miniaudio/$TAG/LICENSE" \
  -o vendor/miniaudio/LICENSE
```

Then update the tag, commit (`gh api repos/mackron/miniaudio/git/ref/tags/$TAG`),
SHA-256 (`shasum -a 256 vendor/miniaudio/miniaudio.h`) and dates above, check
the license is unchanged, and run `zig build test` and `zig build cross`.

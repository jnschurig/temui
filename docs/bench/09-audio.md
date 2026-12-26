# Item 09 — Audio verification

Roadmap item [09](../roadmap/09-audio.md). Decisions: [D8](../decisions.md#d8-timing-and-speed--decoupled-emulation-and-presentation), [D10](../decisions.md#d10-audio--miniaudio-one-audible-client-per-session). Raw data: [`09-data/`](09-data/).

## Summary

- **Audio pacing holds the core's rate.** Over 600 s at 1× with the test core, Ghostty ran **35991 frames in 600.1 s** and Rex **35992 in 600.0 s**: 59.98 fps, **0.03 % under 60**, within the 0.1 % criterion. Both had **0 underruns and 0 overruns**. Listening to the 440 Hz tone for the whole Ghostty run found no crackle.
- **The buffer stays at the target.** The buffered audio, sampled once a second, stayed between 66 and 80 ms (mean 77 ms in Ghostty, 70 ms in Rex) for the full 10 minutes, with no growth or shrinkage. The target is 64 ms. The readings are higher by up to one emulated frame plus one device period (16.7 + 10 ms), because a frame is pushed whenever the fill drops below the target. That is inside the range the plan allows: [target − one period, target + one frame + one period].
- **A real game sounds right.** snes9x 1.63 with Final Fantasy III (32040 Hz, resampled to 48000 Hz) played correctly through USB-C earbuds for 195 s with 0 underruns and 0 overruns. Going to 2× and back to 1×, pause and resume, the browser round trip (`e`, `i`) and quitting were all click-free by ear. In the audio menu, every volume step down to 0 % and back, and mute and unmute, logged as expected. The status line showed `MUTED` while muted.
- **No audio, and no device.** `--no-audio` showed `NO AUDIO` in the status line and paced on the wall clock (59.99 fps). The Linux aarch64 build in a stock `debian:bookworm-slim` container, with no ALSA, PulseAudio, JACK or PipeWire libraries, started normally. It logged `no audio device; playing silently with wall-clock pacing` and ran at 59.95 fps. This also confirms the binary needs no audio library to start (D10).
- **Two one-second dips came from outside temui.** At 05:31:58Z and 05:32:19Z both runs (separate processes, in separate terminals) ran 54–55 frames instead of 60, then went on at 60 with no catch-up burst and no underrun. The two processes dipped in the same seconds, so the system stalled both, not temui's loop. With audio pacing, a device that consumes less for a moment slows emulation instead of underrunning, as designed. The macOS log had nothing for those seconds.

## Method

| | |
|---|---|
| Machine | Apple M2 Max, macOS 26.7.3 |
| Terminals | Ghostty 1.4.0 (kitty graphics with shm); Rex 0.1.0-preview.19 (kitty graphics with inline zlib) |
| Device | Core Audio: MacBook Pro Speakers (pacing runs), Pixel USB-C earbuds (snes9x run). Both granted **48000 Hz, a 480-frame (10.0 ms) period × 3 (30.0 ms buffer)**: the 10 ms asked for |
| Build | `zig build -Doptimize=ReleaseSafe`, branch `09-audio`, miniaudio 0.11.26 |
| Cores | The in-repo test core (60 fps, 48000 Hz, 440 Hz tone); snes9x 1.63 204ea1c (60.099 fps, 32040 Hz) |
| Date | 2026-12-04 |

[`09-data/verify.sh`](09-data/verify.sh) runs `temui play` on the test core at 1× with `--overlay` and appends its results: the device line, the summary, and from the per-second stats (skipping the first second) the fps range, the buffered-ms range and mean, and the counters. Ghostty's run played the tone and was listened to by the project owner. Rex's run ran at the same time with `TONE=off` (`temui_test_tone=off`: silent samples, same count, so the pacing is the same and nothing audible runs unattended). The snes9x checks and the browser round trip were done by hand in Ghostty. The run with no device used the container shown above, under `script` for a pty, with `--renderer ascii`.

**Reproduce:** `zig build -Doptimize=ReleaseSafe`, then in each terminal `docs/bench/09-data/verify.sh <terminal>` (add `TONE=off` for silence).

## Results

### Pacing (600 s, 1×, `--overlay`)

| Terminal | Tone | Frames | Seconds | Emu fps | Per-second fps (count) | Buffered ms min / max / mean | Underruns | Overruns |
|---|---|--:|--:|--:|---|--:|--:|--:|
| Ghostty | on | 35991 | 600.1 | 59.98 | 60: 593, 59: 2, 61: 1, 62: 1, 54: 2 | 66 / 80 / 76.9 | 0 | 0 |
| Rex | off | 35992 | 600.0 | 59.98 | 60: 533, 59: 32, 61: 31, 62: 1, 55: 2 | 66 / 76 / 70.2 | 0 | 0 |

The single 62 is the first second, where the empty buffer is refilled (4 frames back to back) before audio fades in. 59 and 61 are a frame landing on either side of a one-second sampling boundary. The 9 frames missing from 36000 are most of the two dips.

### snes9x (Final Fantasy III, 195 s)

| Check | Result |
|---|---|
| Sound at 1× | correct (by ear) |
| 2× and back to 1× | silent at 2× (`audio 0 ms` in the stats), fades back in, no pop |
| Pause / resume | no pop |
| `e` to the browser, `i` back | silent in the browser, fades back in, no pop |
| Audio menu (Space `a`) | volume 100 → 80 → 60 → 40 → 20 → 0 → 20 %, mute and unmute ×4; ramps click-free |
| Quit | no pop |
| Buffered ms at 1× | 64–79, a sawtooth: a 32040.5 Hz frame is 799.9 device frames, so the fill after each push drifts against the 1-s sampling |
| Underruns / overruns | 0 / 0 |

### No audio

| Run | Log | Summary |
|---|---|---|
| `--no-audio` (Rex, macOS) | `audio: off (--no-audio)` | 180 frames in 3.0 s, 59.99 fps; `audio: none (turned off with --no-audio)` |
| No device (Linux aarch64 container) | `audio: none: no audio device; playing silently with wall-clock pacing` | 180 frames in 3.0 s, 59.95 fps; `audio: none (no audio device)` |

A device failing mid-game wasn't provoked by hand. On macOS miniaudio follows the default device itself, so a stop is hard to cause there. The stop path (wall-clock pacing, logged once, no stall) is covered by `Engine`'s unit tests.

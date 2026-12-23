# Item 12 — What the control server costs

Roadmap item [12](../roadmap/12-control-protocol-and-registry.md). Decision: [D6](../decisions.md). Raw data: [`12-data/`](12-data/).

## Summary

- **All three targets are met**, on the test core, whose frames are far cheaper than a real core's:

| Target | Result |
|---|---|
| A server without clients costs at most 1 % | **0.12 %**, within the noise |
| One 60 fps viewer costs at most 5 % | **0.14 %**, within the noise |
| A paused instance uses under 0.1 % CPU | **0.0000 %**, with or without a viewer |

- **A 240 fps viewer costs 0.31 %** of the frame rate (0.19 % in CPU cycles).
- **Instances don't slow each other much.** Eight unthrottled ones ran 81,667 frames/s together, 96 % of eight times one alone.
- **The first measurement missed the 1 % target, and that was a real problem**, now fixed: see [Finding](#finding-poll-gives-up-the-cpu).

## Method

| | |
|---|---|
| Machine | Apple M2 Max (8 performance and 4 efficiency cores), macOS 27.3 |
| Build | `zig build bench` (ReleaseFast, temui and the test core too), branch `12-control-protocol-and-registry` |
| Core | The in-repo test core, 256×224: about 93 µs per frame |
| Date | 2026-12-22 |

`temui-bench control` runs the real `temui run --headless` as subprocesses, in a runtime directory of their own and without the user's environment or config.

- **One instance:** `--frames 20000` in each case, once per round, for 5 rounds, each starting with another case. A run is timed from its start to its exit, less a `--frames 1` run of the same kind in that round. Costs are against the same round's run with `--no-server`; "no server, again" is a second one, and so shows the noise. The viewer attaches over the socket and reads its events, but not the frames in shared memory.
- **Side by side:** 1, 2, 4 and 8 instances without a frame limit; each one's `info` is read twice, 3 s apart.
- **Paused:** the process's CPU time over 3 s, with no client connected, and with a viewer attached at 60 fps.

CPU cycles, instructions and CPU time come from `proc_pid_rusage`, so they are measured on macOS only. Cycles and instructions vary less than time does, but don't show time spent off the CPU: the targets are judged by time.

**Reproduce:** `zig build bench-control` (about a minute; leave the machine alone meanwhile). It reports and never fails on a number (D14).

## Results

### One instance, unthrottled

Cost per frame against no server, in %: median (min to max) of 5 rounds.

| Case | Frames/s | Events/s | Time | Cycles | Instructions |
|---|--:|--:|--:|--:|--:|
| No server | 10718 | – | – | – | – |
| No server, again | 10700 | – | 0.26 (−0.65 to 0.77) | 0.05 (−0.41 to 0.10) | −0.00 (−0.01 to 0.00) |
| Server, no clients | 10706 | – | 0.12 (−0.51 to 0.52) | −0.04 (−0.19 to 0.02) | 0.01 (0.01 to 0.01) |
| One viewer, 60 fps | 10706 | 60.0 | 0.14 (−0.78 to 0.47) | 0.09 (0.04 to 0.14) | 0.04 (0.04 to 0.04) |
| One viewer, 240 fps | 10674 | 239.9 | 0.31 (−0.16 to 0.98) | 0.19 (0.10 to 0.29) | 0.08 (0.08 to 0.08) |

Two equal runs differ by up to 0.8 % in time, so the first two costs in time can't be told from zero. The instruction counts can: they grow with the server and with the viewer's rate, by less than 0.1 %.

### Side by side, unthrottled

| Instances | Total frames/s | Slowest | Fastest | Against one alone |
|--:|--:|--:|--:|--:|
| 1 | 10684 | 10684 | 10684 | 100 % |
| 2 | 21134 | 10550 | 10584 | 99 % |
| 4 | 41487 | 10351 | 10392 | 97 % |
| 8 | 81667 | 10113 | 10315 | 96 % |

The machine has 8 performance cores. More instances than that weren't measured.

## Finding: `poll` gives up the CPU

The first full run had the server without clients at **2.25 %** in time (−0.20 to 4.53), over the target, but only 0.49 % in cycles. The rest was time off the CPU, some 10 µs for each of the loop's once-per-ms looks at its sockets.

The look was a `poll` with a timeout of 0. On macOS that doesn't return at once. Measured alone, on a pipe and a listening socket:

| Call | Time | Of it on the CPU |
|---|--:|--:|
| `poll`, timeout 0 | 18.0 µs | 5.8 µs |
| `kevent`, timeout 0 | 13.8 µs | 3.2 µs |
| `select`, timeout 0 | 1.3 µs | 1.1 µs |
| `accept`, non-blocking | 0.7 µs | 0.5 µs |

The server's sockets are all non-blocking, so an unthrottled run now calls `Server.service` directly, still at most once per ms, without asking `poll` first. That brought the cost to the 0.12 % above. A paced or paused run still waits in `poll`, which is what it is for.

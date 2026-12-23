# 24 · Crisp scaling

> Seed prompt for `/spec-and-dev docs/roadmap/24-crisp-scaling.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Kitty-graphics frames look pixel-sharp at any window size, including a fullscreen terminal, instead of blurry.

## Context
- D7: the kitty renderer sends frames at native resolution (for example 256×224) and the terminal stretches them over the fitted cell box (`c=`/`r=`, `src/render/kitty.zig`). Ghostty and Rex scale with linear filtering, so a fullscreen 4K window blurs a roughly 9× blow-up. The kitty protocol has no key that asks for nearest-neighbour scaling, so temui has to do the scaling itself.
- D7 rejects "scaling in temui" because it wastes bandwidth. This item revisits that trade-off and amends D7 with what it measures.
- Cell pixel size comes from `term/caps.zig` (`CSI 16 t`, then `TIOCGWINSZ`, then an assumed 10×20). The box's pixel size is `cols × cell.w` by `rows × cell.h`.
- Frame budgets from 02 and 04 (M2 Max, 256×224, 60 fps): temui costs 0.3–0.6 ms per frame, and temui plus the terminal costs 3.7 ms (Ghostty, shm) and 5.9 ms (Rex, zlib). Rex drops inline images of 10 MB or more.
- The cores' display aspect is not always square pixels (SNES 8:7). `layout.fit` already letterboxes to the core's aspect.

## In scope
- A scale mode for the kitty renderer:
  - **sharp** (proposed default): temui enlarges the frame by the largest whole-number factor per axis that fits the box, copying each pixel as a hard-edged block. The terminal stretches only the remainder (less than 2×), which gives the usual "sharp bilinear" look.
  - **nearest**: temui scales to the exact box pixel size. Every edge is hard, and pixel widths may come out uneven.
  - **smooth**: today's behaviour. The terminal does all the scaling.
- A `--scale` flag on `play` and `browse`. The config key follows in 10 if 10 hasn't landed yet.
- Rescaling on resize, and reusing the scaled buffer between frames so steady-state play doesn't allocate.
- A cap on the uploaded image size, with a per-transport default, so a large window never exceeds Rex's 10 MB inline limit or the frame budget. Over the cap, the factor steps down.
- Falling back to smooth when the cell size is assumed rather than reported.
- Benchmarks at fullscreen sizes (1080p, 1440p, 4K) for each transport in Ghostty and Rex, recorded in `docs/bench/24-crisp-scaling.md`, and a D7 amendment based on them.

## Out of scope
- Half-block and ASCII, which already draw at cell resolution.
- Sixel (17), which scales in temui anyway.
- Shader-style filters: CRT, scanlines, xBR.
- Partial-image updates (`a=f`) and faster zlib (parallel slices, libdeflate). Take them up only if the benchmarks show a transport missing 60 fps at a capped size.

## Acceptance sketch
- In Ghostty and Rex fullscreen, sharp mode shows hard pixel edges, and a golden test pins the scaled output of the test core's pattern for a few box sizes.
- Ghostty with shm and Rex with inline zlib hold 60 fps at 4K in sharp mode, or the cap keeps them at 60 fps and the benchmark notes say what it costs.
- Smooth mode is byte-for-byte unchanged from today.
- D7 is amended in the same commit, with the measured costs.

## Depends on
- [04](./04-renderers.md): the kitty renderer and layout.

## Open questions for the cycle's interview
- Default mode: sharp, or nearest? Should the default differ for local and remote (inline-only) sessions?
- Non-square pixels: use separate whole-number factors per axis, or one factor with the terminal correcting the aspect?
- Cap: express it as pixels, bytes, or a measured per-frame time budget? Should it be per terminal (XTVERSION), like the transport order?
- Should sharp mode upscale when the box is smaller than the native frame (a small split pane), or always leave that case to the terminal?
- Does the scaled buffer live in the renderer, or is it shared with the attach/detach viewer (13)?

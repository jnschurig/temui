# 26 · Status line truncation

> Seed prompt for `/spec-and-dev docs/roadmap/26-status-line-truncation.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
When the status line is too narrow, the least useful text goes first and the text at each end of the line goes last.

## Context
- D15: the status line is built from left, center and right component lists (06); item 10 makes the lists configurable.
- Today the center is cut first, then the right segment from its end, then the left, so the outermost text (fps and speed) goes early.

## In scope
- Cut the center (the game's name) first.
- Then the left and right segments lose text from their inner edges, so the text at each end of the line goes last.
- Golden tests at several widths, for the game and browser lines.

## Out of scope
- New components or a new layout model.

## Acceptance sketch
- At every width from the full line down to a handful of cells, fps and speed are the last text to go.

## Depends on
- [06](./06-keyboard-input-and-modes.md): the status line.

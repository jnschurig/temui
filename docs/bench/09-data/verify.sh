#!/bin/sh
# Roadmap 09, step 8: the 10-minute audio pacing run with the test core.
#   docs/bench/09-data/verify.sh TAG [seconds]      # e.g. ghostty, rex
# TONE=off plays silent samples (same pacing, device still open).
# Log: .local/play-logs/09/TAG-pace.log; results appended to
# .local/play-logs/09/results.txt.
set -u
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
TAG=${1:?usage: verify.sh TAG [seconds]}
SECS=${2:-600}
L=$PWD/.local/play-logs/09
mkdir -p "$L"
LOG=$L/$TAG-pace.log
set -- play testdata/testcore.rom --core zig-out/lib/temui_test_libretro.dylib \
  --overlay --duration "$SECS" --log-file "$LOG"
[ "${TONE:-on}" = off ] && set -- "$@" --option temui_test_tone=off
./zig-out/bin/temui "$@"
rc=$?
{
  echo "== $TAG ($SECS s, tone ${TONE:-on}) rc=$rc"
  grep -o 'opened .*' "$LOG"
  grep -o 'summary: .*' "$LOG"
  # Per-second stats after the first second: emu fps, buffered ms, counters.
  grep -o 'info(play): stats: .*' "$LOG" | sed 1d | awk '{
		for (i = 1; i <= NF; i++) {
			if ($i == "emu") e = $(i + 1)
			if ($i == "audio") a = $(i + 1)
			if ($i == "underruns") u = $(i - 1)
			if ($i == "overruns") o = $(i - 1)
		}
		n++; if (n == 1) { u0 = u; amin = a; amax = a; emin = e; emax = e }
		if (a < amin) amin = a; if (a > amax) amax = a
		if (e < emin) emin = e; if (e > emax) emax = e
		s += a
	} END {
		printf "per-second (%d samples after the first): emu %s..%s fps, audio %s..%s ms (mean %.1f), underruns %d after the first second (%d total), overruns %d\n",
			n, emin, emax, amin, amax, s / n, u - u0, u, o
	}'
} | tee -a "$L/results.txt"

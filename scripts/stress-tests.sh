#!/usr/bin/env bash
# Runs the unit-test binary repeatedly beside one busy loop per CPU, each
# run under a time limit, and names every test that failed, crashed or hung.
#
#   scripts/stress-tests.sh [runs] [limit-seconds]    (defaults: 20, 300)
#   STRESS_BUILD_ARGS=-Dtest-filter=input_test scripts/stress-tests.sh 200 60
#
# POSIX only (macOS, Linux). Each run's output is kept under $TMPDIR.
set -uo pipefail

runs=${1:-20}
limit=${2:-300}
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root" || exit 1

# Extra arguments for `zig build`, e.g. STRESS_BUILD_ARGS=-Dtest-filter=input_test.
# shellcheck disable=SC2086
zig build test-bin ${STRESS_BUILD_ARGS:-} || exit 1
bin=$root/zig-out/bin/temui-tests
out=$(mktemp -d "${TMPDIR:-/tmp}/temui-stress.XXXXXX")
cpus=$(getconf _NPROCESSORS_ONLN)

load=()
cleanup() { [ ${#load[@]} -gt 0 ] && kill "${load[@]}" 2>/dev/null; }
trap cleanup EXIT
trap 'exit 130' INT TERM
for _ in $(seq "$cpus"); do
  (while :; do :; done) &
  load+=($!)
done
echo "stress: $runs runs, ${limit}s limit each, $cpus busy loops; logs in $out"

# The test runner prints "i/N name..." then OK, SKIP or FAIL (stderr not a
# tty). The last started test is the one a hang or crash happened in.
last_started() { grep -E '^[0-9]+/[0-9]+ ' "$1" | tail -1 | sed -E 's/^[0-9]+\/[0-9]+ //; s/\.\.\..*$//'; }
# A crash the runner's handler then hung in shows as a hang; say so.
crash_note() { grep -qE 'Segmentation fault|panic|Illegal instruction|Bus error' "$1" && echo " after a crash: $(grep -m1 -E 'Segmentation fault|panic|Illegal instruction|Bus error' "$1" | sed -E 's/^.*\.\.\.//')"; }

bad=0
report=$out/report.txt
: >"$report"
for i in $(seq "$runs"); do
  log=$out/run-$i.log
  start=$(date +%s)
  "$bin" >"$log" 2>&1 &
  pid=$!
  (
    sleep "$limit"
    kill -0 "$pid" 2>/dev/null || exit 0
    echo "TIMEOUT" >"$log.timeout"
    # Where every thread is, if gdb is there (Linux). Yama's ptrace scope
    # can refuse a non-root attach; then try passwordless sudo.
    if command -v gdb >/dev/null; then
      gdb -p "$pid" -batch -ex 'thread apply all bt' >"$log.threads" 2>&1
      if grep -qE 'Could not attach|not permitted' "$log.threads"; then
        sudo -n gdb -p "$pid" -batch -ex 'thread apply all bt' >"$log.threads" 2>&1
      fi
    fi
    kill -KILL "$pid" 2>/dev/null
  ) &
  killer=$!
  wait "$pid"
  status=$?
  kill "$killer" 2>/dev/null
  wait "$killer" 2>/dev/null
  took=$(($(date +%s) - start))

  if [ -e "$log.timeout" ]; then
    line="hang: $(last_started "$log") (killed after ${limit}s)$(crash_note "$log")"
  elif [ "$status" -ne 0 ]; then
    fails=$(sed -nE 's/^[0-9]+\/[0-9]+ (.*)\.\.\.FAIL.*$/\1/p' "$log")
    if [ -n "$fails" ]; then
      line=$(printf 'fail: %s\n' "$fails")
    else
      line="crash (exit $status): $(last_started "$log")"
    fi
  else
    line=""
  fi
  if [ -n "$line" ]; then
    bad=$((bad + 1))
    printf '%s\n' "$line" >>"$report"
    printf 'run %d/%d: %ds\n%s\n  log: %s\n' "$i" "$runs" "$took" "$line" "$log"
    [ -s "$log.threads" ] && printf '  threads: %s\n' "$log.threads"
  else
    printf 'run %d/%d: ok (%ds)\n' "$i" "$runs" "$took"
  fi
done

if [ "$bad" -eq 0 ]; then
  echo "stress: all $runs runs passed"
  exit 0
fi
echo "stress: $bad of $runs runs failed; by test:"
sort "$report" | uniq -c | sort -rn
exit 1

#!/usr/bin/env bash
set -uo pipefail

runs=${1:-20}
limit=${2:-300}
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root" || exit 1

read -ra build_args <<<"${STRESS_BUILD_ARGS:-}"
zig build test-bin ${build_args[@]+"${build_args[@]}"} || exit 1
bin=$root/zig-out/bin/temui-tests
out=$(mktemp -d "${TMPDIR:-/tmp}/temui-stress.XXXXXX")
cpus=$(getconf _NPROCESSORS_ONLN)
shards=$((cpus / 2))
[ "$shards" -gt 8 ] && shards=8
[ "$shards" -lt 1 ] && shards=1
shards=${STRESS_SHARDS:-$shards}

load=()
trap '[ ${#load[@]} -gt 0 ] && kill "${load[@]}" 2>/dev/null' EXIT
trap 'exit 130' INT TERM
for _ in $(seq "$cpus"); do
  (while :; do :; done) &
  load+=($!)
done
echo "stress: $runs runs of $shards shards, ${limit}s limit each, $cpus busy loops; logs in $out"

last_started() { grep -E '^[0-9]+/[0-9]+ ' "$1" | tail -1 | sed -E 's/^[0-9]+\/[0-9]+ //; s/\.\.\..*$//'; }
failed_tests() {
  awk '
    /^[0-9]+\/[0-9]+ / { name = $0; sub(/^[0-9]+\/[0-9]+ /, "", name); sub(/\.\.\..*$/, "", name) }
    /FAIL \([A-Za-z0-9_]+\)$/ { print name }
  ' "$1"
}
leaks_and_logged_errors() { grep -E '^[0-9]+ (errors were logged|tests leaked memory)\.$' "$1"; }
crash_note() { grep -qE 'Segmentation fault|panic|Illegal instruction|Bus error' "$1" && echo " after a crash: $(grep -m1 -E 'Segmentation fault|panic|Illegal instruction|Bus error' "$1" | sed -E 's/^.*\.\.\.//')"; }

report=$out/report.txt
: >"$report"

run_shard() {
  local i=$1 shard=$2 log pid killer status fails line
  log=$out/run-$i-$shard.log
  "$bin" "--shard=$shard/$shards" >"$log" 2>&1 &
  pid=$!
  (
    sleep "$limit"
    kill -0 "$pid" 2>/dev/null || exit 0
    echo "TIMEOUT" >"$log.timeout"
    if command -v gdb >/dev/null; then
      gdb -p "$pid" -batch -ex 'thread apply all bt' >"$log.threads" 2>&1
      if grep -qE 'Could not attach|not permitted' "$log.threads"; then
        { sudo -n gdb -p "$pid" -batch -ex 'thread apply all bt'; } >"$log.threads" 2>&1
      fi
    fi
    kill -KILL "$pid" 2>/dev/null
  ) &
  killer=$!
  wait "$pid"
  status=$?
  kill "$killer" 2>/dev/null
  wait "$killer" 2>/dev/null

  if [ -e "$log.timeout" ]; then
    line="hang: $(last_started "$log") (killed after ${limit}s)$(crash_note "$log")"
  elif [ "$status" -ne 0 ]; then
    fails=$(failed_tests "$log")
    [ -n "$fails" ] || fails=$(leaks_and_logged_errors "$log")
    if [ -n "$fails" ]; then
      line="fail: ${fails//$'\n'/$'\n'fail: }"
    else
      line="crash (exit $status): $(last_started "$log")"
    fi
  else
    line=""
  fi
  [ -z "$line" ] && return 0
  printf '%s\n' "$line" >>"$report"
  printf '%s\n  log: %s\n' "$line" "$log"
  [ -s "$log.threads" ] && printf '  threads: %s\n' "$log.threads"
  return 1
}

bad=0
for i in $(seq "$runs"); do
  start=$(date +%s)
  pids=()
  for shard in $(seq "$shards"); do
    run_shard "$i" "$shard" &
    pids+=($!)
  done
  result=ok
  for pid in "${pids[@]}"; do wait "$pid" || result=FAILED; done
  [ "$result" = ok ] || bad=$((bad + 1))
  printf 'run %d/%d: %s (%ds)\n' "$i" "$runs" "$result" "$(($(date +%s) - start))"
done

if [ "$bad" -eq 0 ]; then
  echo "stress: all $runs runs passed"
  exit 0
fi
echo "stress: $bad of $runs runs failed; by test:"
sort "$report" | uniq -c | sort -rn
exit 1

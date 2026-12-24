#!/usr/bin/env bash
set -u
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1
OUT=$1 WIN=$2 SC=$3 ROMS=$4; shift 4
mkdir -p "$OUT"
BIN=$PWD/zig-out/bin/temui
n=0
snap() {
  n=$((n + 1))
  f="$OUT/$SC-$(printf %02d $n)-$1"
  rex capture -s "$REX_SESSION" -b "$B" >"$f.txt"
  screencapture -x -o -l "$WIN" "$f.png"
}
chord() {
  case $1 in
  ' ') echo space ;; :) echo 'shift+[Semicolon]' ;; '?') echo 'shift+[Slash]' ;;
  '~') echo 'shift+[Backquote]' ;; [[:upper:]]) echo "shift+$(echo "$1" | tr "[:upper:]" "[:lower:]")" ;;
  *) echo "$1" ;;
  esac
}
key() { for k; do rex send-key -s "$REX_SESSION" -b "$B" "$(chord "$k")"; done; }
typ() {
  printf '%s\n' "$1" | fold -w1 | while IFS= read -r c; do key "$c"; done
}
pause() { perl -e "select(undef,undef,undef,$1)"; }
read -ra wrap <<<"${WRAP:-}"
B=$(rex split -s "$REX_SESSION" -b "$REX_BLOCK" --split=right --ratio 60 --focus=false --keep-open --json -c "$ROMS" -- ${wrap[@]+"${wrap[@]}"} \
  "$BIN" --verbose --log-file "$OUT/$SC.log" "$@" | jq -r '.block_ids[0]') || exit 1
echo "block $B"
pause 2

play() {
  snap start
  key j
  pause 0.3
  key l
  pause 0.8
  snap snes
  key /
  typ mario
  pause 0.3
  snap search
  key enter
  pause 0.3
  snap filter-kept
  key enter
  pause 3
  snap launched
  key ctrl+]
  pause 0.3
  key e
  pause 1
  snap browser-over-game
  key i
  pause 1.5
  snap resumed
  key e
  pause 1
  key h
  pause 0.8
  snap parent
  key k
  pause 0.2
  key l
  pause 0.8
  key enter
  pause 0.5
  snap switch-prompt
  key enter
  pause 3
  snap gb-launched
  key ctrl+]
  pause 0.3
  key space
  pause 0.3
  snap menu
  key r
  pause 0.3
  snap reset-prompt
  key enter
  pause 1
  snap reset
  key e
  pause 1
  key h
  pause 0.8
  key j
  pause 0.2
  key l
  pause 0.8
  key /
  typ mario
  key enter
  pause 0.3
  key enter
  pause 0.5
  snap switch-back-prompt
  key enter
  pause 3
  snap snes-reloaded
  key ctrl+]
  pause 0.3
  key p
  pause 0.3
  key e
  pause 1
  key i
  pause 1
  snap paused-kept
  key p
  pause 1
  snap unpaused
  key space
  key q
  pause 0.3
  snap quit-prompt
  key enter
  pause 1
}
browse() {
  snap start-saved
  key :
  typ '~'
  typ /ga
  key tab
  pause 0.5
  snap complete-1
  typ r
  key tab
  pause 0.5
  snap complete-2
  key enter
  pause 0.8
  snap path-enter
  key :
  typ nope
  key enter
  pause 0.5
  snap path-missing
  key escape
  key '?'
  pause 0.3
  snap help
  key j
  key j
  key G
  pause 0.3
  snap help-bottom
  key escape
  key R
  pause 0.5
  snap reread
  key /
  typ "?zz"
  pause 0.3
  snap search-question
  key escape
  key ctrl+c
  pause 0.3
  snap ctrl-c
  key escape
  key space
  pause 0.3
  snap menu
  key q
  key enter
  pause 1
}
install() {
  key :
  typ "$ROMS/gb/"
  key enter
  pause 0.8
  key enter
  pause 0.5
  snap install-prompt
  key enter
  pause 0.3
  snap installing
  key escape
  pause 0.5
  snap cancelled
  pause 2
  key enter
  pause 0.3
  key enter
  i=0
  while [ $i -lt 60 ] && ! rg -q 'launch:' "$OUT/$SC.log" 2>/dev/null; do
    pause 0.5
    i=$((i + 1))
  done
  pause 2
  snap launched
  key ctrl+]
  pause 0.3
  key space
  key q
  key enter
  pause 1
}
stuck() {
  pause 0.5
  snap waiting
  pause 3
  snap fallback
  key :
  typ "$STUCK"
  key enter
  pause 1
  snap reading
  key escape
  pause 0.3
  snap abandoned
  key escape
  key R
  pause 0.5
  snap busy
  key space
  key q
  key enter
  pause 1
  snap quit
}
quick() {
  snap start
  key enter
  pause 3
  snap launched
  key ctrl+]
  pause 0.3
  key e
  pause 1
  snap browser
  key i
  pause 1
  snap resumed
  key space
  key q
  key enter
  pause 1
}
"$SC"
rex block call -s "$REX_SESSION" -b "$B" process | jq -c '{running, last_exit}'
rex capture -s "$REX_SESSION" -b "$B" --trim | tail -3

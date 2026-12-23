#!/bin/bash
# Mindscape on PhoneBox (Mac). Shows the Obsidian vault as a live galaxy on the phone panel, lit up by Agent Pulse.
#   bash phonebox-mindscape.sh                 install or update
#   bash phonebox-mindscape.sh --folders-only  captions show the folder, never the note's name
#   bash phonebox-mindscape.sh --no-jump       the phone does not switch to the page by itself
#   bash phonebox-mindscape.sh --no-wander     the camera rests on the whole galaxy when nothing happens
#   bash phonebox-mindscape.sh --no-orbits     suns and planets stay where their notes are
#   bash phonebox-mindscape.sh --no-black-holes  no black hole
#   bash phonebox-mindscape.sh --test          30 seconds of demo pulses
#   bash phonebox-mindscape.sh --undo          remove everything this script added
# The vault is only read. Data goes only to PhoneBox on this Mac and from there to your phone.
set -euo pipefail
DIR="$HOME/.phonebox-mindscape"
LABEL="com.phonebox.mindscape"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/phonebox-mindscape.log"
export PHONEBOX_API="http://127.0.0.1:8765"
APP="$DIR/PhoneBox Mindscape.app"
BIN="$APP/Contents/MacOS/phonebox-mindscape"
APPID="com.phonebox.mindscape.app"
AP="$HOME/.agent-pulse/bin/agent-pulse"
say() { printf '%s\n' "$*"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

MODE=install LABELS=full JUMP=install VAULT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --undo) MODE=undo ;;
    --test) MODE=test ;;
    --folders-only) LABELS=folder ;;
    --no-jump) JUMP=install-no-jump ;;
    --no-wander) export MINDSCAPE_WANDER=0 ;;
    --no-orbits) export MINDSCAPE_ORBITS=0 ;;
    --no-black-holes) export MINDSCAPE_HOLES=0 ;;
    --vault) shift; VAULT="${1:-}" ;;
    *) die "unknown option $1" ;;
  esac
  shift
done

# the real interpreter behind /usr/bin/python3, so that macOS asks about it by name
PY=""
for p in /usr/bin/python3 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
  if [ "$p" = /usr/bin/python3 ] && ! xcode-select -p >/dev/null 2>&1; then continue; fi
  [ -x "$p" ] || continue
  PY="$("$p" -c 'import sys; assert sys.version_info >= (3, 8); print(sys.executable)' 2>/dev/null)" && [ -n "$PY" ] && break
  PY=""
done
[ -n "$PY" ] || die "Python 3 was not found. Run: brew install python"

if [ -z "$VAULT" ] && [ -f "$HOME/.agent-pulse/vaults.json" ]; then
  VAULT="$("$PY" -c 'import json,sys; v=json.load(open(sys.argv[1])).get("vaults") or [""]; print(v[0])' "$HOME/.agent-pulse/vaults.json")"
fi

stop_job() {
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  pkill -f "$BIN" 2>/dev/null || true
}

if [ "$MODE" = undo ]; then
  stop_job
  if [ -f "$DIR/settings.py" ]; then
    "$PY" "$DIR/settings.py" remove || die "the page could not be removed. Start PhoneBox and run --undo again."
  fi
  tccutil reset SystemPolicyDocumentsFolder "$APPID" >/dev/null 2>&1 || true
  rm -f "$PLIST" "$LOG"
  rm -rf "$DIR"
  say "Removed: the Mindscape page, its rule, the background job and $DIR."
  exit 0
fi

[ -n "$VAULT" ] || die "no vault found in ~/.agent-pulse/vaults.json. Use --vault \"/path/to/vault\"."

if [ "$MODE" = test ]; then
  [ -x "$AP" ] || die "$AP was not found"
  say "Demo pulses for 30 seconds. Watch the phone."
  "$AP" demo --vault "$VAULT" --seconds 30
  exit 0
fi

curl -fsS --noproxy '*' -o /dev/null "$PHONEBOX_API/api/push" || die "PhoneBox does not answer on $PHONEBOX_API. Start it and run this again."
mkdir -p "$DIR" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
chmod 700 "$DIR"

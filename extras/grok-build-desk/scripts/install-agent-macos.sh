#!/usr/bin/env bash
# Builds the agent from this checkout (Apple Silicon) and swaps it into an installed PhoneBox,
# keeping the release build as PhoneBoxAgent.orig.
#   extras/grok-build-desk/scripts/install-agent-macos.sh          build, test, install, restart
#   extras/grok-build-desk/scripts/install-agent-macos.sh --undo   put the original agent back
# Turn off Settings > Updates > "Install new releases automatically" first, or an update replaces this build.
# The build is signed ad hoc: macOS may ask again for incoming connections / Music control, and forgets
# the Accessibility permission (shortcut keys, trackpad) until it is granted again.
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
app="$HOME/Library/Application Support/PhoneBox/app"
plist="$HOME/Library/LaunchAgents/net.oxog.phonebox.agent.plist"

restart() {
  launchctl unload "$plist" 2>/dev/null || true
  pkill -x PhoneBoxAgent 2>/dev/null || true
  sleep 1
  "$@"
  launchctl load "$plist"
}

if [ "${1:-}" = "--undo" ]; then
  [ -f "$app/PhoneBoxAgent.orig" ] || { echo "No backup found."; exit 1; }
  restart cp -f "$app/PhoneBoxAgent.orig" "$app/PhoneBoxAgent"
  echo "Restored the original agent."; exit 0
fi

[ -d "$app" ] || { echo "Install PhoneBox first (setup.sh from the upstream README)."; exit 1; }
if ! command -v dotnet >/dev/null || ! dotnet --list-sdks | grep -q '^10\.'; then brew install dotnet@10; fi
export PATH="$(brew --prefix dotnet@10 2>/dev/null)/bin:$PATH"

cd "$root"
dotnet test agent/PhoneBox.Agent.Tests --nologo -v q \
  --filter 'FullyQualifiedName~GrokBuildSessionsTests|FullyQualifiedName~CursorLabelTests'
rm -rf out
dotnet publish agent/PhoneBox.Agent -c Release -f net10.0 -r osx-arm64 --self-contained true \
  -p:PublishSingleFile=true -o out --nologo -v q
codesign --force --sign - --identifier net.oxog.phonebox.agent out/PhoneBoxAgent

[ -f "$app/PhoneBoxAgent.orig" ] || cp -p "$app/PhoneBoxAgent" "$app/PhoneBoxAgent.orig"
restart cp -f out/PhoneBoxAgent "$app/PhoneBoxAgent"
echo "Installed. Undo: $0 --undo"

#!/usr/bin/env bash
# Installs the YouTube Music helper for the Music page in ~/.phonebox-ytm (macOS).
#   ./setup.sh             install or update the helper, sign in if needed, test a refresh
#   ./setup.sh --launchd   also refresh the lists every 30 minutes in the background
# The sign-in (~/.phonebox-ytm/browser.json) is your Google session: it stays on this Mac, mode 600.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
dir="$HOME/.phonebox-ytm"
mkdir -p "$dir"; chmod 700 "$dir"

py=""
for c in /opt/homebrew/bin/python3 "$(command -v python3 || true)" /usr/bin/python3; do
  [ -x "$c" ] || continue
  if "$c" -c 'import sys; sys.exit(0 if sys.version_info >= (3,10) else 1)' 2>/dev/null; then py="$c"; break; fi
done
[ -n "$py" ] || { brew install python; py=/opt/homebrew/bin/python3; }
echo "==> Python: $("$py" --version)"

[ -x "$dir/venv/bin/python" ] || "$py" -m venv "$dir/venv"
"$dir/venv/bin/pip" install -q --upgrade pip ytmusicapi
install -m 700 "$here/ytm.py" "$here/signin.py" "$dir/"

if [ ! -s "$dir/browser.json" ]; then
  cat <<'EOF'

==> One-time YouTube Music sign-in
  1. In Chrome, open https://music.youtube.com while signed in.
  2. DevTools (Cmd+Option+I) > Network, filter: browse, click Home.
  3. Right-click the newest "browse?..." request > Copy > Copy as cURL (bash).
  Press Enter here when it is on the clipboard (do not paste it anywhere).
EOF
  read -r _
  "$dir/venv/bin/python" "$dir/signin.py"
  pbcopy < /dev/null   # the clipboard held your session
fi

"$dir/venv/bin/python" "$dir/ytm.py" refresh

if [ "${1:-}" = "--launchd" ]; then
  plist="$HOME/Library/LaunchAgents/com.phonebox.ytmusic.plist"
  sed "s#__HOME__#$HOME#g" "$here/com.phonebox.ytmusic.plist.template" > "$plist"
  launchctl unload "$plist" 2>/dev/null || true
  launchctl load "$plist"
  echo "==> Background refresh every 30 minutes: $plist"
fi

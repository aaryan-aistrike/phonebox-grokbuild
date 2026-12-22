
printf '%s\n' "$PY" > "$DIR/python.txt"
printf '%s\n' "$VAULT" > "$DIR/vault.txt"

# The permission belongs to this exact build, so the app is rebuilt only when its source changes.
SUM="$(cksum < "$DIR/app.c")"
if [ ! -x "$BIN" ] || [ "$(cat "$DIR/app.sum" 2>/dev/null)" != "$SUM" ]; then
  stop_job
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS"
  cc -O2 -Wall -o "$BIN" "$DIR/app.c" || die "the small app could not be built. Run: xcode-select --install"
  "$PY" - "$APP/Contents/Info.plist" "$APPID" <<'PYEOF'
import plistlib, sys
with open(sys.argv[1], "wb") as f:
    plistlib.dump({"CFBundleIdentifier": sys.argv[2], "CFBundleName": "PhoneBox Mindscape", "CFBundleDisplayName": "PhoneBox Mindscape",
                   "CFBundleExecutable": "phonebox-mindscape", "CFBundlePackageType": "APPL", "CFBundleVersion": "1",
                   "CFBundleShortVersionString": "1.0", "LSUIElement": True, "LSBackgroundOnly": True,
                   "NSDocumentsFolderUsageDescription": "Shows your Obsidian vault as a live galaxy on the PhoneBox phone panel. Notes are only read."}, f)
PYEOF
  codesign --force --sign - --identifier "$APPID" "$APP" || die "the small app could not be signed"
  tccutil reset SystemPolicyDocumentsFolder "$APPID" >/dev/null 2>&1 || true
  printf '%s\n' "$SUM" > "$DIR/app.sum"
fi

"$PY" - "$DIR/config.json" "$VAULT" "$LABELS" "$PHONEBOX_API" "$PLIST" "$LABEL" "$APP" <<'PYEOF'
import json, plistlib, sys
cfg, vault, labels, api, plist, label, app = sys.argv[1:]
with open(cfg, "w") as f:
    json.dump({"vault": vault, "labels": labels, "api": api}, f)
with open(plist, "wb") as f:
    plistlib.dump({"Label": label, "ProgramArguments": ["/usr/bin/open", "-g", app], "RunAtLoad": True}, f)
PYEOF

"$PY" "$DIR/settings.py" "$JUMP"
say "Page added to PhoneBox."

stop_job
rm -f "$DIR/status.json"
sleep 1
launchctl bootstrap "gui/$(id -u)" "$PLIST" || { sleep 2; launchctl bootstrap "gui/$(id -u)" "$PLIST"; }
say "Started. If macOS asks to let \"PhoneBox Mindscape\" use your Documents folder, click Allow."

state=""
for _ in $(seq 1 120); do
  sleep 1
  [ -f "$DIR/status.json" ] || continue
  state="$("$PY" -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$DIR/status.json" 2>/dev/null || true)"
  case "$state" in ok|no-access) break ;; esac
done
case "$state" in
  ok)
    "$PY" -c 'import json,sys; s=json.load(open(sys.argv[1])); print("Done: %d notes and %d links are on the phone (%d in their Mindscape place)." % (s["notes"], s["links"], s["placed"]))' "$DIR/status.json"
    say "Open the Mindscape page on the phone, then try: bash \"$0\" --test" ;;
  no-access)
    say ""
    say "macOS did not let PhoneBox Mindscape read the vault. To allow it:"
    say "  System Settings > Privacy & Security > Files & Folders > PhoneBox Mindscape > turn on Documents Folder"
    say "Then run this script again."
    exit 1 ;;
  *) say "Not running yet (state: ${state:-none}). If a macOS popup is still open, answer it and run this again. Last lines of the log:"; tail -n 8 "$LOG" 2>/dev/null || true; exit 1 ;;
esac

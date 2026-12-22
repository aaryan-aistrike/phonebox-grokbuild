#!/usr/bin/env bash
# Puts the files in src/ together into the single installer, phonebox-mindscape.sh.
set -euo pipefail
cd "$(dirname "$0")/src"
out=../phonebox-mindscape.sh
{
  cat head.sh
  for f in bridge.py settings.py page.html app.c; do
    printf '\ncat > "$DIR/%s" <<'"'"'MINDSCAPE_EOF'"'"'\n' "$f"
    cat "$f"
    echo MINDSCAPE_EOF
  done
  cat tail.sh
} > "$out"
bash -n "$out"
chmod +x "$out"
echo "Built $(basename "$out")"

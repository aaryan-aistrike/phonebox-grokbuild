#!/usr/bin/env python3
"""Save a YouTube Music sign-in for ytm.py from the clipboard (macOS).

Copy a music.youtube.com "browse" request in Chrome DevTools first, either as
"Copy as cURL (bash)" or its Request Headers, then run this. Nothing is printed
except sizes, header names and the result. The headers are your Google session:
never paste them into a chat, an issue or a commit.
"""
import os, shlex, subprocess, sys
import ytmusicapi

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "browser.json")
NEED = ["cookie", "authorization", "x-goog-authuser", "user-agent", "x-goog-visitor-id", "accept-language",
        "content-type", "origin", "x-origin", "x-youtube-client-name", "x-youtube-client-version"]

clip = subprocess.run(["pbpaste"], capture_output=True, text=True).stdout
h = {}
if clip.lstrip().startswith("curl"):
    t = shlex.split(clip.replace("\\\n", " "))
    for i, a in enumerate(t[:-1]):
        if a in ("-H", "--header") and ":" in t[i + 1]:
            k, v = t[i + 1].split(":", 1)
            h[k.strip().lower()] = v.strip()
        if a in ("-b", "--cookie"):
            h["cookie"] = t[i + 1]
else:
    lines = [l.strip() for l in clip.splitlines()]
    for i, l in enumerate(lines):
        low = l.lower().rstrip(":")
        if low in NEED and i + 1 < len(lines) and l.lower() in (low, low + ":"):
            h[low] = lines[i + 1]                       # "name" on one line, value on the next
        elif ": " in l and l.split(": ", 1)[0].lower() in NEED:
            k, v = l.split(": ", 1)
            h[k.lower()] = v                              # "name: value" on one line

missing = [k for k in ("cookie", "authorization", "x-goog-authuser") if k not in h]
print("clipboard:", len(clip), "chars · found:", sorted(h), "· missing:", missing)
if "cookie" in missing or "x-goog-authuser" in missing:
    sys.exit("The copied request has no cookie. Reload music.youtube.com while signed in, copy the newest browse request, and run again.")
ytmusicapi.setup(filepath=OUT, headers_raw="\n".join(f"{k}: {v}" for k, v in h.items()))
os.chmod(OUT, 0o600)
print("saved sign-in to", OUT)

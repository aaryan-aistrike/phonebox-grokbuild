# Grok Build desk panel

A three-page PhoneBox setup for an old Android phone next to a Mac that runs **Grok Build** (Cursor's desktop
app since 30 Nov 2026): what the coding agents are doing, what they cost, and the music that is playing.
The agent changes it relies on are in this fork (Grok Build sessions, the "Models" label); the step-by-step
setup is in [docs/GROK-BUILD-SETUP.md](../../docs/GROK-BUILD-SETUP.md).

| Page | Widgets (12 × 6 grid) |
|---|---|
| **Work** | `panels/work.html` (Custom HTML, 0,0 · 7×6, no card background) · Quota ring Cursor *Second* (7,0 · 3×3) · Quota ring Cursor *Third* (10,0 · 2×3) · Quota ring Cursor *Fourth* (7,3 · 3×3) |
| **Spend** | `panels/spend.html` (Custom HTML, 0,0 · 12×5, no card background) · Command "Cursor spend updater" running `scripts/cursor-spend-updater.sh` every 300 s (0,5 · 12×1) |
| **Music** | Now playing (0,0 · 5×6) · `panels/music.html` (Custom HTML, 5,0 · 7×6, no card background) |

- **Work** shows only agents that are working or waiting for you (the section shrinks when none are),
  tokens and estimated cost today, the top model, and daily tokens for 14 days. The rings are Cursor's
  *Models*, *Third Party* and *Grok Bot* limits, read through CodexBar.
- **Spend** shows the billed on-demand spend for the current billing cycle (with the cycle's dates), the
  Cursor-metered total since your first recorded day, the average per full month, and a monthly bar chart.
- **Music** controls whatever plays on the Mac and lists YouTube Music *Top songs* (your Replay Mix, or most
  played recently), *For you* and *New releases*; a tap plays the song in the YouTube Music tab in Chrome.

## Data flow

```
codexbar usage / cost ─▶ scripts/cursor-spend-updater.sh ─▶ POST /api/push/cursor-spend ─▶ panels/spend.html
                                                         └▶ POST /api/push/cursor-usage ─▶ panels/work.html
PhoneBox sessions (work frame) ───────────────────────────────────────────────────────────▶ panels/work.html
ytmusicapi ─▶ ytmusic/ytm.py refresh (launchd, 30 min) ─▶ POST /api/push/ytmusic ─────────▶ panels/music.html
panels/music.html tap ─▶ shortcut "play-youtube-music-item" (number) ─▶ ytm.py play N ─▶ Chrome tab
```

The panels run in PhoneBox's Custom HTML sandbox: they only receive data through `window.phonebox` and can
only run shortcuts, so all fetching happens on the Mac. Values are pushed to the agent on `127.0.0.1` only.

## Shortcut

Create it under **Shortcuts › New shortcut** (its id comes from the label, so keep the label):

| Field | Value |
|---|---|
| Label | `Play YouTube Music item` |
| Command | `/Users/<you>/.phonebox-ytm/venv/bin/python` |
| Arguments | `/Users/<you>/.phonebox-ytm/ytm.py play {value}` |
| Takes a number | on, 0 – 199, step 1 |

## Settings used

- **Rules › Music plays → music page**, *only while it lasts* — the phone stays on Music while something plays.
- **Page switching**: *A rule keeps its page at most* `0`; *Rotate through the pages automatically* on,
  every `120` s, pages *Work* and *Spend*.
- **AI agents › Cursor sessions**: on (Grok Build chats come through the same switch).
- **Updates**: *Install new releases automatically* off while running a build of this fork.

## Files that must never be committed

`ytmusic/browser.json` (your Google session), cached lists, and the cost caches in
`~/Library/Caches/PhoneBoxCursor`. The `.gitignore` here covers the first ones; the rest live outside the repo.

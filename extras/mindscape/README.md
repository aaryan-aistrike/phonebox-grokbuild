# Mindscape on PhoneBox

Your Obsidian vault as an anime-style galaxy on the phone panel. Each note is a sun, a planet or a star, and a note
lights up when an AI agent reads or changes it.

![The whole vault on the phone](images/galaxy.jpg)

| An agent goes from note to note | Wander stops at a note |
|---|---|
| ![Claude reads two notes](images/agent-activity.jpg) | ![A hub note with its links](images/wander.jpg) |

*The screenshots use an invented vault.*

The same galaxy is also an Obsidian plugin, where you can click a planet to open the note:
[anime-galaxy-obsidian](https://github.com/aaryan-aistrike/anime-galaxy-obsidian).

## What it does

- **Live activity.** The camera glides to each note an agent opens. One ring means read, three mean edited, and a
  starburst means a new note. The phone switches to this page by itself when an agent starts working.
- **Wander.** When nothing happens, it tours the vault: recent notes, the most touched, the best linked, and ones you
  have forgotten. The button in the corner stops and starts it.
- **40 planets.** Twenty worlds in two colourings, picked per note. A ring means the note changed in the last 7 days.
- **Touch.** One finger turns the galaxy, two fingers zoom, and a sideways swipe with two fingers changes the page.

## You need

- A Mac with PhoneBox running, and a phone paired with it
- Obsidian with the [Mindscape](https://github.com/yigityildiz0/obsidian-mindscape) plugin, which decides where each
  note sits. Without it the notes are scattered at random.
- The [Agent Pulse](https://github.com/yigityildiz0/obsidian-agent-pulse) plugin, for the live activity
- Python 3 and Apple's command line tools (`xcode-select --install`)

Obsidian does not have to be open.

## Install

```bash
bash extras/mindscape/phonebox-mindscape.sh
```

If macOS asks to let **PhoneBox Mindscape** use your Documents folder, click **Allow**. Run the same command again to
update.

| Option | What it does |
|---|---|
| `--test` | 30 seconds of demo activity, without touching any note |
| `--vault "/path/to/vault"` | Choose the vault. Otherwise the first one Agent Pulse knows is used |
| `--folders-only` | For agent activity and Wander, show folder names, never note names |
| `--no-jump` | The phone does not switch to the page by itself |
| `--no-wander` | No tour |
| `--undo` | Remove everything the script added, and put the old home page back |

The first install also makes Mindscape the page the phone rests on, and turns page rotation off. PhoneBox runs a
Command widget only while its page is showing, so the job also keeps widgets with "updater" in their title running
(such as "Cursor spend updater" from [grok-build-desk](../grok-build-desk/README.md)).

## Other looks

Each of these is a complete installer. Run one to switch, and run `phonebox-mindscape.sh` to come back.

| Script | Look |
|---|---|
| `looks/space.sh` | Realistic space: suns, planets and comets on black |
| `looks/cosmos.sh` | Anime colours in deep space |
| `looks/classic.sh` | The first version: glowing dots and lines |

These are older, so they do not have the speed improvements of the main version.

## How it works

```
Obsidian vault (read only) ─┐
Mindscape note positions ───┼─▶ bridge.py ─▶ POST /api/push/mindscape-* (127.0.0.1) ─▶ page.html on the phone
Agent Pulse event log ──────┘
```

- `src/bridge.py` is the background job. It sends note positions, links and names, never what is inside a note.
- `src/page.html` is the galaxy, a PhoneBox Custom HTML widget. It has no libraries and makes no network requests.
- `src/settings.py` adds or removes the page and its rule, and leaves your other pages alone.
- `src/app.c` is a tiny app that starts the job, so that macOS gives the Documents permission to it alone and not to
  Python as a whole.

After changing something in `src`, run `bash extras/mindscape/build.sh` to rebuild the installer.

**Where things go on the Mac:** `~/.phonebox-mindscape`, `~/Library/LaunchAgents/com.phonebox.mindscape.plist` and
`~/Library/Logs/phonebox-mindscape.log`. The first of these holds note names, so do not commit it.

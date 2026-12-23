# Anime galaxy page (Mindscape on PhoneBox)

Your Obsidian vault as a living anime-style galaxy on the phone panel. Each note is a sun, a planet or a star, and a note
lights up when an AI agent reads or changes it.

![The whole vault as a moving galaxy, then a visit to the black hole](images/galaxy.webp)

| An agent goes from note to note | Wander stops at a note |
|---|---|
| ![Claude reads two notes](images/agent-activity.jpg) | ![A recent note with its neighbours](images/wander.jpg) |

| The whole vault | The black hole, and a white hole giving planets back |
|---|---|
| ![The whole vault](images/galaxy.jpg) | ![The black hole up close](images/black-hole.jpg) |

*The pictures use an invented vault.*

Want it on your computer too? [Anime Galaxy for Obsidian](https://github.com/aaryan-aistrike/anime-galaxy-obsidian) opens the
same galaxy in an Obsidian tab, where you can click a planet to open its note. The two work separately.

## What it does

- **Live activity.** The camera glides to each note an agent opens. One ring means read, three mean edited, and a
  starburst means a new note. The phone switches to this page by itself when an agent starts working.
- **Wander.** When nothing happens, it tours the vault: recent notes, the most touched, the best linked, and ones you
  have forgotten. The button in the corner stops and starts it.
- **Orbits.** Your best-linked note is the great sun in the middle. Up to six smaller suns circle it, and well-linked notes
  circle them as planets.
- **A black hole.** It has its own place among the suns. About twice in half a minute it swallows a few planets, and a white
  hole throws them out again like shooting stars. It is only for fun: your notes are not touched.
- **40 planets.** Twenty worlds in two colourings, picked per note. A ring means the note changed in the last 7 days.
- **Touch.** One finger turns the galaxy, two fingers zoom, and a sideways swipe with two fingers changes the page.

## Set it up

You need a Mac, an Android phone and an Obsidian vault. The page works with the normal PhoneBox release.

### 1. PhoneBox

[Install PhoneBox](../../README.md#quick-start) and connect your phone. Open <http://127.0.0.1:8765> on the Mac to check
that it runs.

### 2. Mindscape: where each note sits

Install the [Mindscape](https://github.com/yigityildiz0/obsidian-mindscape#install) plugin in Obsidian, open it once and
wait until the galaxy stops moving. It saves the position of every note, and this page uses them. Without it, the notes are
scattered at random.

### 3. Agent Pulse: what your agents do

Set up [Agent Pulse](https://github.com/yigityildiz0/obsidian-agent-pulse#install) as its README says. In short:

1. Install the plugin.
2. In Obsidian, open **Settings → Agent Pulse → Connect agents** and click **Set up**.
3. Install the `agent-pulse` command.
4. Run `agent-pulse snippet claude` (or `codex`, `cursor` and so on) and add what it prints to the file it names.

Without Agent Pulse the page still shows the galaxy and Wander, but no live activity. In that case, name your vault in the
next step with `--vault`.

### 4. The page

The installer needs Apple's command line tools. If you do not have them, run `xcode-select --install` first.

```sh
curl -fsSLO https://raw.githubusercontent.com/aaryan-aistrike/phonebox-grokbuild/main/extras/mindscape/phonebox-mindscape.sh
bash phonebox-mindscape.sh
```

If macOS asks to let **PhoneBox Mindscape** use your Documents folder, click **Allow**. After this, Obsidian does not have
to be open. Run the same two commands again to update.

| Option | What it does |
|---|---|
| `--test` | 30 seconds of demo activity, without touching any note |
| `--vault "/path/to/vault"` | Choose the vault. Otherwise the first one Agent Pulse knows is used |
| `--folders-only` | For agent activity and Wander, show folder names, never note names |
| `--no-jump` | The phone does not switch to the page by itself |
| `--no-wander` | No tour |
| `--no-orbits` | Suns and planets stay where their notes are |
| `--no-black-holes` | No black hole |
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

## If something is wrong

| What you see | What to do |
|---|---|
| "macOS did not let PhoneBox Mindscape read the vault" | **System Settings → Privacy & Security → Files & Folders → PhoneBox Mindscape**, turn on **Documents Folder**, and run the script again |
| "PhoneBox does not answer" | Start PhoneBox and run the script again |
| The notes are scattered, with no shape | Open Mindscape in Obsidian, let it settle, and wait a minute |
| The galaxy shows, but agents do not light anything up | Run the script with `--test`. If that lights up the phone, the agent's hook is missing: see step 3 |
| A two-finger swipe goes to the wrong page | You changed the order of your pages. Run the script again |

The log is in `~/Library/Logs/phonebox-mindscape.log`.

## How it works

```
Obsidian vault (read only) ─┐
Mindscape note positions ───┼─▶ bridge.py ─▶ POST /api/push/mindscape-* (127.0.0.1) ─▶ page.html on the phone
Agent Pulse event log ──────┘
```

- `src/bridge.py` is the background job. It sends note positions, links and names, never what is inside a note.
- `src/page.html` is the galaxy, a PhoneBox Custom HTML widget. It has no libraries and makes no network requests.
  Stars, links, trails and the black hole are drawn with WebGL, the rest on a 2D canvas (and all of it there without WebGL).
- `src/settings.py` adds or removes the page and its rule, and leaves your other pages alone.
- `src/app.c` is a tiny app that starts the job, so that macOS gives the Documents permission to it alone and not to
  Python as a whole.

After changing something in `src`, run `bash build.sh` in this folder to rebuild the installer.

**Where things go on the Mac:** `~/.phonebox-mindscape`, `~/Library/LaunchAgents/com.phonebox.mindscape.plist` and
`~/Library/Logs/phonebox-mindscape.log`. The first of these holds note names, so do not commit it.

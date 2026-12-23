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

cat > "$DIR/bridge.py" <<'MINDSCAPE_EOF'
#!/usr/bin/env python3
"""Mindscape on PhoneBox: sends the vault's graph and Agent Pulse events to the local PhoneBox agent.

Reads (never writes) the vault. Sends only to PhoneBox on this Mac (127.0.0.1):
  mindscape-graph   note positions, links and folder numbers. No names, no note text.
  mindscape-tour    the notes Wander stops at (recent, most touched, hubs, forgotten), with their names.
  mindscape-pulse   the latest reads/writes, with the note's name (or only its folder with labels=folder).
"""
import base64, hashlib, json, math, os, re, struct, sys, time, traceback
import urllib.error, urllib.parse, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
CONFIG = os.path.join(HERE, "config.json")
STATUS = os.path.join(HERE, "status.json")
COUNTS = os.path.join(HERE, "counts.json")
EXTS = (".md", ".canvas", ".base")
POLL = 0.3            # seconds between looks at the event log
CHECK = 20            # seconds between looks at Mindscape's saved positions
RESCAN = 600          # seconds between full rescans
KEEPALIVE = 60        # seconds between nudges to the PhoneBox updaters (each still runs at its own interval)
PULSE_TTL = 45        # the pulse value (and the page jump it causes) ends this long after the last event
AGENTS = {"grok": "Grok Bot", "cursor": "Grok Build", "human": "Someone"}
KEEP = 12             # events kept in one pulse value
MAX_GRAPH = 60000     # PhoneBox takes 64 KB per value
WIKI = re.compile(r"!?\[\[([^\]|#^\n]+)")
MDLINK = re.compile(r"\]\(<?([^)>#\s]+\.(?:md|canvas|base))", re.I)
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def log(*a):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), *a, flush=True)


def status(state, **kw):
    kw.update(state=state, at=int(time.time()), python=sys.executable)
    tmp = STATUS + ".tmp"
    with open(tmp, "w") as f:
        json.dump(kw, f)
    os.replace(tmp, STATUS)


def call(api, method, path, body=None):
    data = None if body is None else json.dumps(body, separators=(",", ":")).encode()
    req = urllib.request.Request(api + path, data=data, method=method, headers={"Content-Type": "application/json"})
    with OPENER.open(req, timeout=5) as r:
        return r.status


def nudge(api):
    """PhoneBox runs a Command widget only while its page is on the phone. The widgets titled "... updater" feed other
    pages (tokens, spend), so they are asked for here too, now that the phone rests on Mindscape."""
    with OPENER.open(api + "/api/settings", timeout=5) as r:
        pages = json.loads(r.read()).get("pages") or []
    seen = set()
    for p in pages:
        for w in (p.get("widgets") or []) if p.get("enabled") is not False else []:
            o = w.get("options") or {}
            cmd = o.get("commandUnix") or o.get("command")
            if w.get("type") == "command" and cmd and "updater" in str(o.get("title") or "").lower() and cmd not in seen:
                seen.add(cmd)       # the same updater on two pages runs once
                call(api, "GET", "/api/widget/%s/%s" % (urllib.parse.quote(p["id"], safe=""), urllib.parse.quote(w["id"], safe="")))
    return len(seen)


def valid_path(p):
    return (isinstance(p, str) and 0 < len(p) < 1000 and not p.startswith("/") and "\\" not in p
            and p.lower().endswith(EXTS) and not any(s in ("", "..") or s.startswith(".") for s in p.split("/")))


def seed(text, n):
    return int.from_bytes(hashlib.md5((text + str(n)).encode()).digest()[:4], "big") / 2 ** 32 * 2 - 1


class Graph:
    def __init__(self, vault):
        self.vault = vault
        self.links = {}      # path -> (mtime, [raw link])
        self.index = {}
        self.payload = None
        self.version = ""
        self.cache_mtime = None

    def cache_file(self):
        return os.path.join(self.vault, ".obsidian/plugins/mindscape/data.json")

    def read_json(self, path):
        try:
            with open(path, encoding="utf-8") as f:
                v = json.load(f)
            return v if isinstance(v, dict) else {}
        except (FileNotFoundError, ValueError):
            return {}

    def changed(self):
        try:
            return os.stat(self.cache_file()).st_mtime != self.cache_mtime
        except FileNotFoundError:
            return False

    def scan(self):
        os.listdir(self.vault)  # raises PermissionError when macOS has not allowed the folder
        ignored = [x for x in self.read_json(os.path.join(self.vault, ".obsidian/app.json")).get("userIgnoreFilters") or []
                   if isinstance(x, str) and not x.startswith("/")]
        found = {}
        for root, dirs, files in os.walk(self.vault):
            rel = os.path.relpath(root, self.vault)
            rel = "" if rel == "." else rel.replace(os.sep, "/") + "/"
            dirs[:] = sorted(d for d in dirs if not d.startswith(".") and d not in ("node_modules", "__pycache__")
                             and not any((rel + d + "/").startswith(i) for i in ignored))
            for f in files:
                p = rel + f
                if valid_path(p):
                    try:
                        st = os.stat(os.path.join(root, f))
                        found[p] = (st.st_mtime, st.st_size)
                    except OSError:
                        pass
        return found

    def raw_links(self, path, mtime):
        old = self.links.get(path)
        if old and old[0] == mtime:
            return old[1]
        out = []
        if path.endswith(".md"):
            try:
                with open(os.path.join(self.vault, path), encoding="utf-8", errors="ignore") as f:
                    text = f.read(4000000)
                out = [m.strip().rstrip("\\") for m in WIKI.findall(text)]
                out += [m.replace("%20", " ") for m in MDLINK.findall(text) if "://" not in m]
            except OSError:
                pass
        self.links[path] = (mtime, out)
        return out

    def build(self):
        try:
            self.cache_mtime = os.stat(self.cache_file()).st_mtime
        except FileNotFoundError:
            self.cache_mtime = None
        cache = self.read_json(self.cache_file()).get("positionCache") or {}
        files = self.scan()
        self.links = {p: v for p, v in self.links.items() if p in files}
        names = sorted(files)
        full = {n.lower(): n for n in names}
        base = {}
        for n in sorted(names, key=lambda n: (n.count("/"), len(n), n)):
            b = n.rsplit("/", 1)[-1].lower()
            base.setdefault(b, n)
            if b.endswith(".md"):
                base.setdefault(b[:-3], n)

        def resolve(src, raw):
            r = raw.strip().lower()
            here = os.path.normpath(os.path.join(os.path.dirname(src), r)).replace(os.sep, "/").lower()
            for c in (r, r + ".md", here, here + ".md"):
                if c in full:
                    return full[c]
            return base.get(r.rsplit("/", 1)[-1])

        edges, near = set(), {}
        for n in names:
            for raw in self.raw_links(n, files[n]):
                t = resolve(n, raw)
                if t and t != n:
                    edges.add((n, t) if n < t else (t, n))
                    near.setdefault(n, set()).add(t)
                    near.setdefault(t, set()).add(n)

        pos = {}
        for n in names:
            v = cache.get(n)
            if isinstance(v, list) and len(v) == 3 and all(isinstance(x, (int, float)) and math.isfinite(x) for x in v):
                pos[n] = v
        # a note Mindscape has not placed yet goes next to what it links to, else into its folder's area
        folder = {}
        for n, v in pos.items():
            folder.setdefault(n.rsplit("/", 1)[0] if "/" in n else "", []).append(v)
        size = max([abs(c) for v in pos.values() for c in v] or [500.0]) or 500.0
        placed = dict(pos)
        for n in names:
            if n in placed:
                continue
            # sorted, so the same vault always gives the same picture
            around = ([pos[t] for t in sorted(near.get(n, ())) if t in pos]
                      or folder.get(n.rsplit("/", 1)[0] if "/" in n else ""))
            spread = size * 0.05
            if around:
                c = [sum(v[i] for v in around) / len(around) for i in range(3)]
            else:
                c, spread = [0.0, 0.0, 0.0], size * 0.8
            placed[n] = [c[0] + seed(n, 0) * spread, c[1] + seed(n, 1) * spread * 0.5, c[2] + seed(n, 2) * spread]

        names = names[:65000]
        self.index = {n: i for i, n in enumerate(names)}
        tops = {}
        for n in names:
            if "/" in n:
                t = n.split("/")[0]
                tops[t] = tops.get(t, 0) + 1
        order = {t: min(i + 1, 255) for i, t in enumerate(sorted(tops, key=lambda t: (-tops[t], t)))}
        k = 32000.0 / max(max(abs(c) for v in placed.values() for c in v) if placed else 1.0, 1.0)
        xyz = b"".join(struct.pack("<3h", *(int(round(c * k)) for c in placed[n])) for n in names)
        grp = bytes(order[n.split("/")[0]] if "/" in n else 0 for n in names)
        # a very big vault: keep the links that fit
        ed = sorted(edges, key=lambda e: (len(near[e[0]]) + len(near[e[1]]), e))
        ed = [e for e in ed if e[0] in self.index and e[1] in self.index]
        room = MAX_GRAPH - 300 - (len(xyz) + 2 * len(grp)) * 4 // 3
        if room < 0:
            raise ValueError("the vault has too many notes for one PhoneBox value (%d)" % len(names))
        ed = ed[:room * 3 // 16]
        lnk = b"".join(struct.pack("<2H", self.index[a], self.index[b]) for a, b in ed)
        b64 = lambda b: base64.b64encode(b).decode()
        body = {"n": len(names), "p": b64(xyz), "g": b64(grp), "l": b64(lnk),
                "h": b64(bytes(hashlib.md5(n.encode()).digest()[0] for n in names))}   # a number of its own for each note: picks its planet
        self.version = hashlib.md5(json.dumps(body, sort_keys=True).encode()).hexdigest()[:10]
        body["v"] = self.version
        self.payload = body
        self.files, self.near = files, near
        self.counts = {"notes": len(names), "links": len(ed), "placed": len(pos)}
        return self


class Touches:
    """How often agents opened each note. Kept in its own file, since Agent Pulse clears its log now and then."""

    def __init__(self, log_dir):
        self.last, self.notes, self.dirty = 0, {}, False
        try:
            with open(COUNTS, encoding="utf-8") as f:
                d = json.load(f)
            self.last, self.notes = int(d["last"]), {k: [int(v[0]), int(v[1])] for k, v in d["notes"].items()}
        except (OSError, ValueError, KeyError, TypeError, IndexError):
            pass
        seen = self.last                        # what was logged while this job was not running
        for name in ("events.1.jsonl", "events.jsonl"):
            try:
                with open(os.path.join(log_dir, name), "rb") as f:
                    for line in f:
                        try:
                            e = json.loads(line)
                        except ValueError:
                            continue
                        if isinstance(e, dict) and isinstance(e.get("ts"), int) and e["ts"] > seen and e.get("op") in ("read", "write", "create") and valid_path(e.get("path")):
                            self.add(e)
            except FileNotFoundError:
                pass
        self.save()

    def add(self, e):
        if e.get("agent") == "human":
            return
        ts = e["ts"] if isinstance(e.get("ts"), int) else int(time.time() * 1000)
        n = self.notes.setdefault(e["path"], [0, 0])
        n[0] += 1
        n[1] = max(n[1], ts)
        self.last = max(self.last, ts)
        self.dirty = True

    def save(self):
        if self.dirty:
            with open(COUNTS + ".tmp", "w", encoding="utf-8") as f:
                json.dump({"last": self.last, "notes": self.notes}, f, ensure_ascii=False)
            os.replace(COUNTS + ".tmp", COUNTS)
            self.dirty = False


def make_tour(graph, touches, mode, each=16):
    ix, files, near = graph.index, graph.files, graph.near
    real = [n for n in ix if n.endswith(".md") and files[n][1] > 80]
    deg = lambda n: len(near.get(n, ()))

    def stop(n, value):
        around = [] if mode == "folder" else [[ix[t], label(t, mode)[:34]] for t in sorted(near.get(n, ()), key=lambda t: (-deg(t), t))[:7] if t in ix]
        return [ix[n], label(n, mode), value, around]

    def quiet(n):   # last time anyone changed or opened it, by day, so that ties are mixed and not alphabetical
        return int(max(files[n][0], touches.notes.get(n, [0, 0])[1] / 1000) // 86400), seed(n, 9)
    recent = sorted(real, key=lambda n: (-files[n][0], n))[:each]
    most = sorted((n for n in touches.notes if n in ix), key=lambda n: (-touches.notes[n][0], n))[:each]
    hubs = sorted((n for n in real if deg(n) > 2), key=lambda n: (-deg(n), n))[:each]
    old = [n for n in sorted(real, key=quiet) if n not in recent][:each]
    today = sorted((n for n in real if files[n][0] > time.time() - 7 * 86400), key=lambda n: -files[n][0])[:60]   # changed this week: these wear a ring
    return {"v": graph.version, "n": [ix[n] for n in today], "s": {"r": [stop(n, int(files[n][0])) for n in recent], "m": [stop(n, touches.notes[n][0]) for n in most],
                                      "h": [stop(n, deg(n)) for n in hubs], "f": [stop(n, int(files[n][0])) for n in old]}}


class Tail:
    """Follows the event log from its end; the agent-pulse tool may rotate it."""

    def __init__(self, path):
        self.path, self.ino, self.pos, self.rest = path, None, 0, b""
        try:
            s = os.stat(path)
            self.ino, self.pos = s.st_ino, s.st_size
        except FileNotFoundError:
            pass

    def read(self):
        try:
            s = os.stat(self.path)
        except FileNotFoundError:
            return []
        if s.st_ino != self.ino or s.st_size < self.pos:
            self.ino, self.pos, self.rest = s.st_ino, 0, b""
        if s.st_size == self.pos:
            return []
        with open(self.path, "rb") as f:
            f.seek(self.pos)
            data = f.read(1 << 20)
        self.pos += len(data)
        lines = (self.rest + data).split(b"\n")
        self.rest = lines.pop()[-65536:]
        out = []
        for line in lines:
            try:
                e = json.loads(line)
            except ValueError:
                continue
            if isinstance(e, dict) and e.get("op") in ("read", "write", "create") and valid_path(e.get("path")):
                out.append(e)
        return out


def label(path, mode):
    if mode == "folder":
        return path.split("/")[0] if "/" in path else "vault"
    name = path.rsplit("/", 1)[-1]
    return (name[:-3] if name.lower().endswith(".md") else name)[:80]


def run():
    with open(CONFIG) as f:
        cfg = json.load(f)
    vault, api, mode = cfg["vault"], cfg.get("api", "http://127.0.0.1:8765"), cfg.get("labels", "full")
    graph = Graph(vault).build()
    tail = Tail(os.path.join(vault, ".agent-pulse", "events.jsonl"))
    touches = Touches(os.path.join(vault, ".agent-pulse"))
    tour, tour_sent, next_tour = None, None, 0.0
    log("ready", json.dumps(graph.counts))
    sent = None            # graph version PhoneBox has
    seq = int(time.time() * 1000)
    recent, waiting = [], False
    next_check, next_scan, retry = time.time() + CHECK, time.time() + RESCAN, 0.0
    live = (None, 0.0)     # who the pop-up last named, and when
    down, missing, next_nudge, updaters = False, {}, 0.0, None
    while True:
        now = time.time()
        events = tail.read()
        # a note the graph does not know is probably new: look again, but at most once a minute for the same one
        unknown = [e["path"] for e in events if e["path"] not in graph.index and now - missing.get(e["path"], 0) > 60]
        rebuild = now >= next_scan or bool(unknown)
        if now >= next_check:
            next_check = now + CHECK
            touches.save()
            rebuild = rebuild or graph.changed()
            # PhoneBox may have been reinstalled or its values cleared
            try:
                call(api, "GET", "/api/push/mindscape-graph")
            except urllib.error.HTTPError as e:
                if e.code == 404:
                    sent = None
            except OSError:
                pass
        if rebuild:
            next_scan = now + RESCAN
            graph.build()
            missing = {p: t for p, t in missing.items() if now - t < 60}
            missing.update((p, now) for p in unknown if p not in graph.index)
            next_tour = 0.0
        for e in events:
            touches.add(e)
            seq = max(seq + 1, int(now * 1000))
            recent.append([seq, str(e.get("agent") or "agent")[:24], e["op"][0], e["path"]])
            waiting = True
        recent = recent[-KEEP:]
        if now >= next_tour:
            next_tour = now + 120
            tour = make_tour(graph, touches, mode)
        if now >= retry and (sent != graph.version or waiting or tour != tour_sent):
            try:
                if sent != graph.version:
                    call(api, "POST", "/api/push/mindscape-graph", graph.payload)
                    sent = graph.version
                    status("ok", **graph.counts)
                    tour_sent = None
                if tour != tour_sent:
                    call(api, "POST", "/api/push/mindscape-tour", tour)
                    tour_sent = tour
                if waiting:
                    # after an outage, old activity is not replayed as if it were live
                    recent = [r for r in recent if now * 1000 - r[0] < PULSE_TTL * 1000]
                    if recent:
                        call(api, "POST", "/api/push/mindscape-pulse?ttl=%d" % PULSE_TTL, {"v": graph.version, "e": [
                            [s, a, op, graph.index.get(p, -1), label(p, mode)] for s, a, op, p in recent]})
                        # plain words for the pop-up of the rule that opens the page
                        who = AGENTS.get(recent[-1][1], recent[-1][1].capitalize())
                        # (each value sent makes PhoneBox send all of them to the phone again, so only when needed)
                        if who != live[0] or now - live[1] > PULSE_TTL / 3:
                            call(api, "POST", "/api/push/mindscape-live?ttl=%d" % PULSE_TTL, who + " is in your vault")
                            live = (who, now)
                    waiting = False
                if down:
                    log("PhoneBox is back")
                down = False
            except OSError as e:
                retry = now + 5
                live = (None, 0.0)
                if not down:
                    log("PhoneBox does not answer:", e)
                    status("no-phonebox", error=str(e))
                down = True
        if now >= next_nudge:
            next_nudge = now + KEEPALIVE
            try:
                n = nudge(api)
                if n != updaters:
                    updaters = n
                    log("keeping %d PhoneBox updater(s) running" % n)
            except (OSError, ValueError):
                pass
        time.sleep(POLL)


def main():
    while True:
        try:
            run()
        except PermissionError as e:
            log("macOS has not allowed the vault folder:", e)
            status("no-access", error=str(e))
        except KeyboardInterrupt:
            return
        except Exception as e:
            log(traceback.format_exc())
            status("error", error=str(e))
        time.sleep(10)


if __name__ == "__main__":
    main()
MINDSCAPE_EOF

cat > "$DIR/settings.py" <<'MINDSCAPE_EOF'
#!/usr/bin/env python3
"""Adds or removes the Mindscape page in PhoneBox's settings. Nothing else in the settings is changed."""
import json, os, sys, time, urllib.error, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
API = os.environ.get("PHONEBOX_API", "http://127.0.0.1:8765")
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
PAGE, RULE = "mindscape", "mindscape-live"


def req(method, path, body=None, headers=None):
    h = {"Content-Type": "application/json"}
    h.update(headers or {})
    r = urllib.request.Request(API + path, method=method, headers=h, data=None if body is None else json.dumps(body, ensure_ascii=False).encode())
    with OPENER.open(r, timeout=15) as x:
        return x.read(), x.headers


def edit(change):
    for attempt in range(4):
        raw, h = req("GET", "/api/settings")
        cfg = json.loads(raw)
        change(cfg)
        try:
            req("PUT", "/api/settings", cfg, {"X-Config-Version": h["X-Config-Version"]})
            return raw
        except urllib.error.HTTPError as e:
            if e.code == 409 and attempt < 3:
                time.sleep(1)       # the settings changed in between: read them again
                continue
            sys.exit("PhoneBox refused the settings (%d): %s" % (e.code, e.read().decode()[:300]))


PRIOR = os.path.join(HERE, "home-before.json")


def make_home(c, prior):
    """Mindscape becomes the page the phone rests on; the page rotation, which would leave it, is turned off."""
    d = c.setdefault("display", {})
    prior.update({"homePage": d.get("homePage"), "rotationEnabled": bool(d.get("rotationEnabled")), "idleReturnSec": d.get("idleReturnSec", 90)})
    d["homePage"] = PAGE
    d["rotationEnabled"] = False
    if not d.get("idleReturnSec", 90):
        d["idleReturnSec"] = 90         # 0 would mean: never go home


def install(jump):
    first = not os.path.exists(PRIOR)   # later runs keep what was chosen in Settings since
    prior = {}

    with open(os.path.join(HERE, "page.html"), encoding="utf-8") as f:
        html = f.read()

    def change(c):
        # a touch on the graph turns it; a two-finger swipe changes the page
        page = {"id": PAGE, "title": "Mindscape", "icon": "\U0001F9E0", "enabled": True, "upright": True, "widgets": [
            {"id": "mindscape-graph", "type": "html", "x": 0, "y": 0, "w": 12, "h": 6,
             "upright": {"x": 0, "y": 0, "w": 6, "h": 12}, "options": {"html": html, "transparent": True}}]}
        pages = c.setdefault("pages", [])
        at = next((i for i, p in enumerate(pages) if p.get("id") == PAGE), None)
        if at is None:
            pages.append(page)
        else:
            old = pages[at]                       # an update keeps the title, order and layout set in Settings
            w = next((w for w in old.get("widgets") or [] if w.get("id") == "mindscape-graph"), None)
            if w:
                w.setdefault("options", {})["html"] = html
                if w.get("h") == 5:               # the first version left a row free
                    w["h"] = 6
                if (w.get("upright") or {}).get("h") == 11:
                    w["upright"]["h"] = 12
            else:
                pages[at] = page
        # this look runs to the edges of the screen
        for p in pages:
            if p.get("id") == PAGE:
                p["appearance"] = dict(p.get("appearance") or {}, pagePadding=0)
                for w in p.get("widgets") or []:
                    if w.get("id") == "mindscape-graph":
                        w["appearance"] = dict(w.get("appearance") or {}, radius=0)
        shown = [p.get("id") for p in pages if p.get("enabled") is not False]
        i = shown.index(PAGE) if PAGE in shown else 0
        near = [shown[i - 1], shown[(i + 1) % len(shown)]] if len(shown) > 1 else ["", ""]   # wraps round
        w = next(w for p in pages if p.get("id") == PAGE for w in p["widgets"] if w.get("id") == "mindscape-graph")
        w["options"]["html"] = html.replace("/*WANDER*/true/*END*/", "false" if os.environ.get("MINDSCAPE_WANDER") == "0" else "true").replace("/*ORBITS*/true/*END*/", "false" if os.environ.get("MINDSCAPE_ORBITS") == "0" else "true").replace("/*HOLES*/true/*END*/", "false" if os.environ.get("MINDSCAPE_HOLES") == "0" else "true").replace("/*PAGES*/['', '']/*END*/", json.dumps(near))
        rules = c.get("rules") or []
        old = next((r for r in rules if r.get("id") == RULE), None)
        rule = {"id": RULE, "name": "Mindscape", "enabled": True, "when": "push", "match": "mindscape-live",
                "then": "goto", "page": PAGE, "whileActive": False, "priority": 3}
        if not jump:
            rules = [r for r in rules if r.get("id") != RULE]
        elif old is None:
            rules.append(rule)
        else:
            old["match"] = "mindscape-live"
            old["whileActive"] = False      # True made PhoneBox count down "Back to Mindscape" after every visit
        c["rules"] = rules
        if first:
            make_home(c, prior)

    raw = edit(change)
    with open(os.path.join(HERE, "settings-before.json"), "wb") as f:
        f.write(raw)
    os.chmod(f.name, 0o600)
    if first:
        with open(PRIOR, "w") as f:
            json.dump(prior, f)
        print("Mindscape is now the home page (page rotation is off).")
    now = json.loads(req("GET", "/api/settings")[0])
    if not any(p.get("id") == PAGE for p in now.get("pages") or []):
        sys.exit("PhoneBox did not keep the Mindscape page")


def remove():
    prior = {}
    if os.path.exists(PRIOR):
        with open(PRIOR) as f:
            prior = json.load(f)

    def change(c):
        d = c.get("display") or {}
        if prior and d.get("homePage") == PAGE:
            for k, v in prior.items():
                if v is None:
                    d.pop(k, None)
                else:
                    d[k] = v
        c["pages"] = [p for p in c.get("pages") or [] if p.get("id") != PAGE]
        c["rules"] = [r for r in c.get("rules") or [] if r.get("id") != RULE]
    edit(change)
    for k in ("mindscape-graph", "mindscape-pulse", "mindscape-tour", "mindscape-live"):
        try:
            req("DELETE", "/api/push/" + k)
        except urllib.error.HTTPError:
            pass


if __name__ == "__main__":
    try:
        remove() if sys.argv[1] == "remove" else install(sys.argv[1] == "install")
    except OSError as e:
        sys.exit("PhoneBox does not answer on %s: %s" % (API, e))
MINDSCAPE_EOF

cat > "$DIR/page.html" <<'MINDSCAPE_EOF'
<style>
  html,body{background:transparent}
  canvas{position:absolute;inset:0;width:100%;height:100%;touch-action:none;display:block}
  #cap{position:absolute;left:14px;bottom:10px;right:14px;pointer-events:none;display:flex;flex-direction:column;align-items:flex-start}
  .c{display:flex;align-items:center;max-width:100%;font-size:15px;line-height:1.35;margin-top:4px;padding:2px 26px 2px 10px;font-weight:800;font-style:italic;border-left:4px solid #ff8fc8;background:linear-gradient(90deg,rgba(36,20,92,.86),rgba(36,20,92,.5) 70%,rgba(36,20,92,0));text-shadow:-1.5px -1.5px 0 #1b1145,1.5px -1.5px 0 #1b1145,-1.5px 1.5px 0 #1b1145,1.5px 1.5px 0 #1b1145,0 3px 0 rgba(27,17,69,.7);transition:opacity .6s;animation:slam .28s cubic-bezier(.2,1.5,.4,1)}
  @keyframes slam{from{transform:translateX(-46px) scaleX(1.12);opacity:0}to{transform:none;opacity:1}}
  .c i{flex:none;width:9px;height:9px;transform:rotate(45deg);margin-right:9px}
  .c b{flex:none;font-weight:900;margin-right:6px}
  .c span{color:#ffd9ee;flex:none;margin-right:6px}
  .c em{color:#fff;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;padding-right:3px}
  #card{position:absolute;left:0;top:0;max-width:94%;pointer-events:none;opacity:0;font-style:italic;text-shadow:-1.5px -1.5px 0 #1b1145,1.5px -1.5px 0 #1b1145,-1.5px 1.5px 0 #1b1145,1.5px 1.5px 0 #1b1145,0 3px 0 rgba(27,17,69,.7)}
  #card b{display:block;font-size:21px;font-weight:900;line-height:1.3;padding:0 4px 1px 2px;border-bottom:3px solid #ff8fc8;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  #card span{display:block;font-size:14px;font-weight:700;color:#ffe6a8;margin-top:3px}
  #btn{position:absolute;right:10px;bottom:8px;height:34px;padding:0 14px;border-radius:9px;border:2px solid #1b1145;background:#5b3aa8;color:#ffe3f3;font:italic 800 13px Roboto,system-ui,sans-serif;opacity:.85}
  #btn.on{color:#ffe3f3;border-color:#ff8fc8;background:rgba(60,32,130,.75)}
  #msg{position:absolute;inset:0;display:flex;align-items:center;justify-content:center;text-align:center;color:#8a94a3;font-size:16px;padding:20px;pointer-events:none}
</style>
<canvas id="bg"></canvas><canvas id="cv"></canvas><div id="cap"></div><div id="card"><b></b><span></span></div><button id="btn">Wander</button><div id="msg">Waiting for the graph from the Mac…</div>
<script>
(function () {
  // Kept to older JavaScript on purpose: the panel is an old phone.
  var PAL = ['#ffffff', '#5cc4ff', '#c493ff', '#46ecca', '#ffc25a', '#ff78b4', '#9cf784', '#fff07a', '#86dcff', '#f49cff'];
  var AGENT = { grok: ['Grok Bot', '#ffffff'], cursor: ['Grok Build', '#5ad1ff'], claude: ['Claude', '#ff8f66'], codex: ['Codex', '#3ddc97'],
    gemini: ['Gemini', '#a78bfa'], antigravity: ['Antigravity', '#4285f4'], human: ['You', '#ffd166'] };
  var OPS = { r: 'read', w: 'edited', c: 'created' }, LIFE = 9000, TRAVEL = 700, LINKGLOW = 0.24;
  var cv = document.getElementById('cv'), bg = document.getElementById('bg'), cap = document.getElementById('cap'), msg = document.getElementById('msg');
  var g = cv.getContext('2d'), W = 0, H = 0, dpr = 1, quality = 1;
  var N = 0, P = null, G = null, L = null, D = null, S = null, ver = '', R = 1;
  var yaw = 0.6, pitch = 0.62, zoom = 1, touched = -1e9;
  var pulses = [], lastSeq = 0, first = true, lastOf = {}, sprites = {}, edges = [], TILT = 0.62, FIT = 1, MID = 0;
  var BD = 1, tourAt = 0, WANDER = /*WANDER*/true/*END*/, ORBITS = /*ORBITS*/true/*END*/, HOLES = /*HOLES*/true/*END*/, DIM = 0.12, doc = document, cam = [0, 0, 0, 3.1, 1, 0, 0], vel = [0, 0, 0, 0, 0, 0, 0], tour = null, at = {}, stop = null, lit = null, goal = -1, mode = '', since = 0, active = 0, stops = 0, been = [], visits = [], moving = false;

  function bytes(s) { var b = atob(s), a = new Uint8Array(b.length); for (var i = 0; i < b.length; i++) a[i] = b.charCodeAt(i); return a; }
  function agent(a) { return AGENT[a] || [a.charAt(0).toUpperCase() + a.slice(1), '#7ee0ff']; }
  function rgba(hex, al) { var n = parseInt(hex.slice(1), 16); return 'rgba(' + (n >> 16) + ',' + (n >> 8 & 255) + ',' + (n & 255) + ',' + al + ')'; }
  function sprite(c, hot) {
    var k = c + (hot ? 'h' : ''); if (sprites[k]) return sprites[k];
    var s = document.createElement('canvas'), z = hot ? 96 : 32, x; s.width = s.height = z; x = s.getContext('2d');
    var r = x.createRadialGradient(z / 2, z / 2, 0, z / 2, z / 2, z / 2);
    r.addColorStop(0, '#fff'); r.addColorStop(hot ? 0.12 : 0.22, c); r.addColorStop(hot ? 0.3 : 0.42, rgba(c, 0.32)); r.addColorStop(1, rgba(c, 0));
    x.fillStyle = r; x.fillRect(0, 0, z, z); return sprites[k] = s;
  }
  function star(x, cx, cy, a, b) { x.beginPath(); for (var i = 0; i < 8; i++) { var q = i * 0.7854, l = i % 2 ? b : a; x.lineTo(cx + Math.cos(q) * l, cy + Math.sin(q) * l); } x.closePath(); x.fill(); }
  function twinkle(c) {
    var k = c + 't'; if (sprites[k]) return sprites[k];
    var s = canvas(64), x = s.getContext('2d'), q = x.createRadialGradient(32, 32, 0, 32, 32, 26); q.addColorStop(0, rgba(c, 0.75)); q.addColorStop(0.45, rgba(c, 0.22)); q.addColorStop(1, rgba(c, 0)); x.fillStyle = q; x.fillRect(0, 0, 64, 64);
    x.fillStyle = c; star(x, 32, 32, 31, 6.5); x.fillStyle = '#fff'; star(x, 32, 32, 21, 5); return sprites[k] = s;
  }
  // ---- suns, planets and rings. Each kind is painted once and then only copied.
  var K = null, KEYS = [], BODY = null, ORDER = [], NEW = {}, art = {};
  function canvas(z) { var c = document.createElement('canvas'); c.width = c.height = z; return c; }
  function dice(n) { var v = n * 48271 % 2147483647 || 1; return function () { v = v * 48271 % 2147483647; return v / 2147483647; }; }
  function tone(hex, k) { var n = parseInt(hex.slice(1), 16), f = function (v) { return Math.round(k < 0 ? v * (1 + k) : v + (255 - v) * k); }; return 'rgb(' + f(n >> 16) + ',' + f(n >> 8 & 255) + ',' + f(n & 255) + ')'; }
  // a planet lit from the right; it is turned so that this side faces its sun
  // twenty worlds, each in two colourings: [base, dark, light, accent]
  var WORLDS = [
    ['#f0a35a', '#b4532f', '#ffe3ad', '#fff4d8', '#6fd3e8', '#2b7fb8', '#d4fbff', '#ffffff'],     // 0 banded giant with a storm
    ['#3f8ef0', '#2157b8', '#4fd36a', '#ffffff', '#35b8c9', '#1b6e92', '#ffcf6b', '#ffffff'],     // 1 oceans, land, clouds
    ['#b9b3c9', '#7d7596', '#e9e4f4', '#5f587a', '#d9b48f', '#96704f', '#f6e2c6', '#7a583d'],     // 2 cratered moon
    ['#4a1f35', '#2a1024', '#ff7a2f', '#ffd84d', '#1f2b4d', '#121a33', '#38e0ff', '#c8fbff'],     // 3 lava / plasma cracks
    ['#c9f1ff', '#79c3ee', '#ffffff', '#4f9bd8', '#e6d9ff', '#a88be8', '#ffffff', '#7c5fd0'],     // 4 cracked ice with caps
    ['#f2b04c', '#c9752b', '#ffdd8e', '#8f4a1d', '#e8745a', '#a93d3f', '#ffb394', '#6f2530'],     // 5 desert dunes
    ['#ff8cc6', '#e0529b', '#ffffff', '#ffd1ea', '#8ff0c0', '#34b98a', '#ffffff', '#d8ffea'],     // 6 candy swirl
    ['#8ed04b', '#4b8f2c', '#d9ff7a', '#2f5f22', '#b06be0', '#6f35a8', '#f0b2ff', '#45206e'],     // 7 bubbling slime
    ['#a77bff', '#6b3fd6', '#e2ceff', '#ffffff', '#ff6f91', '#c22f62', '#ffc4d2', '#ffffff'],     // 8 cut crystal
    ['#3d52b0', '#2a3a86', '#ffe27a', '#ffa05c', '#7a45b8', '#56308c', '#8ff7ff', '#ff94dc'],     // 9 night side full of cities
    ['#f7f2e8', '#2c2a4a', '#ffffff', '#ff6b6b', '#ffe066', '#3b2f63', '#fff6c4', '#ff7eb6'],     // 10 bold stripes
    ['#5a3fd0', '#2f1f8a', '#ff8ae2', '#ffffff', '#17788f', '#0c4560', '#7dffcf', '#ffffff'],     // 11 a galaxy in a ball
    ['#d8482f', '#8c2324', '#ff9a6b', '#5a1420', '#c98a3a', '#7d4a1c', '#f5cd84', '#4f2c12'],     // 12 canyons
    ['#5fe0c5', '#2aa08f', '#ffffff', '#ff8fb8', '#ffb3c7', '#ec6f95', '#ffffff', '#7ac8ff'],     // 13 polka dots
    ['#33456e', '#1d2a4a', '#58f0ff', '#ffffff', '#5b3340', '#351c28', '#ffb347', '#ffffff'],     // 14 machine world, hexagons
    ['#ffcf4a', '#ff8b3d', '#6a4bd8', '#ffffff', '#5fd6ff', '#2f8fe0', '#ff6fa8', '#ffffff'],     // 15 two halves and a belt
    ['#3aa35a', '#1f6b45', '#9be86e', '#f7a8d8', '#d95f9c', '#94316f', '#ffc2e2', '#fff2a8'],     // 16 forests in bloom
    ['#c7c9d9', '#8a8db0', '#f5f6ff', '#6b6f9c', '#7a86c4', '#4a5492', '#c4d0ff', '#2f3870'],     // 17 marble
    ['#ff9a3d', '#e0611f', '#ffd08a', '#a83c10', '#7cc7ff', '#3f8fe0', '#d6efff', '#2560a8'],     // 18 ribbed gourd
    ['#2f9bd0', '#1a5f98', '#d6f6ff', '#ffffff', '#7b5bd6', '#4a2f9e', '#e6dcff', '#ffffff']      // 19 great whirlpool
  ];
  // lit from the right; it is turned so that this side faces its sun. halo: the colour of the note's folder
  function planet(model, tint, halo) {
    var key = 'p' + model + '_' + tint + halo; if (art[key]) return art[key];
    var pal = WORLDS[model].slice(tint * 4, tint * 4 + 4), col = pal[0], dark = pal[1], light = pal[2], extra = pal[3];
    var z = 112, m = z / 2, rad = 44, c = canvas(z), x = c.getContext('2d'), rnd = dice(model * 613 + tint * 89 + 17), i, y, q, k, a, late = null;
    var blob = function (bx, by, br, f, sx) { x.fillStyle = f; x.beginPath(); x.ellipse(bx, by, br * (sx || 1), br, 0, 0, 6.2832); x.fill(); };
    var line = function (f, w, pts) { x.strokeStyle = f; x.lineWidth = w; x.lineJoin = x.lineCap = 'round'; x.beginPath(); pts.forEach(function (p, n) { if (n) x.lineTo(p[0], p[1]); else x.moveTo(p[0], p[1]); }); x.stroke(); };
    var band = function (y0, h0, f, bend) { x.fillStyle = f; x.beginPath(); x.moveTo(0, y0); x.quadraticCurveTo(m, y0 + bend, z, y0); x.lineTo(z, y0 + h0); x.quadraticCurveTo(m, y0 + h0 + bend, 0, y0 + h0); x.fill(); };
    var crack = function (f, w, n) { for (var u = 0; u < n; u++) { var px = m + (rnd() - 0.5) * 70, py = m + (rnd() - 0.5) * 70, d = rnd() * 6.28, pts = [[px, py]]; for (var v = 0; v < 5; v++) { d += (rnd() - 0.5) * 1.5; px += Math.cos(d) * 12; py += Math.sin(d) * 12; pts.push([px, py]); } line(f, w, pts); } };
    q = x.createRadialGradient(m, m, rad * 0.9, m, m, m); q.addColorStop(0, rgba(halo, 0.5)); q.addColorStop(0.5, rgba(halo, 0.16)); q.addColorStop(1, rgba(halo, 0)); x.fillStyle = q; x.fillRect(0, 0, z, z);   // air
    x.save(); x.beginPath(); x.arc(m, m, rad, 0, 6.2832); x.clip(); x.fillStyle = col; x.fillRect(0, 0, z, z);
    if (model === 0) { band(14, 8, light, 7); band(27, 6, dark, 7); band(38, 11, light, 7); band(55, 9, dark, 7); band(69, 5, light, 7); band(79, 9, dark, 7); blob(66, 66, 8, extra, 1.7); blob(66, 66, 4.6, dark, 1.8); }
    else if (model === 1) { [[38, 34, 13], [50, 42, 11], [44, 54, 8], [76, 66, 12], [66, 76, 9], [84, 52, 6], [30, 78, 7]].forEach(function (b) { blob(b[0], b[1], b[2] + 2, dark); }); [[38, 34, 13], [50, 42, 11], [44, 54, 8], [76, 66, 12], [66, 76, 9], [84, 52, 6], [30, 78, 7]].forEach(function (b) { blob(b[0], b[1], b[2], light); }); x.globalAlpha = 0.9; [[30, 25, 40], [56, 48, 34], [38, 88, 38]].forEach(function (b) { line(extra, 5, [[b[0], b[1]], [b[0] + b[2] / 2, b[1] + 3], [b[0] + b[2], b[1] - 1]]); }); x.globalAlpha = 1; }
    else if (model === 2) { [[42, 40, 12], [72, 34, 7], [66, 66, 14], [36, 74, 8], [86, 58, 6], [52, 90, 7], [54, 22, 5]].forEach(function (b) { blob(b[0] + 1.5, b[1] + 1.5, b[2] + 1.5, light); blob(b[0], b[1], b[2], dark); blob(b[0] + b[2] * 0.2, b[1] + b[2] * 0.2, b[2] * 0.6, extra); }); }
    else if (model === 3) { for (i = 0; i < 9; i++) blob(rnd() * z, rnd() * z, 7 + rnd() * 9, dark); late = function () { rnd = dice(77); crack(light, 5.5, 7); rnd = dice(77); crack(extra, 2, 7); blob(44, 62, 7, light); blob(44, 62, 4, extra); }; }
    else if (model === 4) { band(-6, 32, light, 14); band(88, 40, light, -12); crack(dark, 3, 7); crack(extra, 1.4, 6); }
    else if (model === 5) { for (i = 0; i < 7; i++) { y = 16 + i * 13; x.fillStyle = i % 2 ? dark : light; x.beginPath(); x.moveTo(0, y); x.bezierCurveTo(30, y - 15, 46, y + 15, 66, y); x.bezierCurveTo(82, y - 11, 98, y + 8, z, y - 3); x.lineTo(z, y + 5); x.bezierCurveTo(98, y + 14, 82, y - 3, 66, y + 6); x.bezierCurveTo(46, y + 20, 30, y - 6, 0, y + 7); x.fill(); } blob(36, 82, 4, extra, 2); blob(76, 31, 3, extra, 2); }
    else if (model === 6) { for (i = 0; i < 6; i++) { x.fillStyle = i % 2 ? light : dark; x.beginPath(); x.moveTo(m, m); for (k = 0; k <= 20; k++) { a = i * 1.0472 + k * 0.12; x.lineTo(m + Math.cos(a) * k * 2.6, m + Math.sin(a) * k * 2.6); } for (k = 20; k >= 0; k--) { a = i * 1.0472 + 0.55 + k * 0.12; x.lineTo(m + Math.cos(a) * k * 2.6, m + Math.sin(a) * k * 2.6); } x.fill(); } blob(m, m, 6, extra); }
    else if (model === 7) { [[40, 38, 14], [70, 50, 17], [46, 74, 12], [78, 82, 9], [68, 24, 8], [26, 58, 7]].forEach(function (b) { blob(b[0], b[1], b[2], dark); blob(b[0] - 1, b[1] - 1.5, b[2] * 0.76, light); blob(b[0] + b[2] * 0.2, b[1] - b[2] * 0.3, b[2] * 0.2, '#ffffff'); }); }
    else if (model === 8) { k = [[56, 10], [92, 32], [100, 66], [72, 98], [34, 98], [12, 64], [20, 30]]; q = [[60, 38], [76, 60], [52, 74], [36, 52]]; for (i = 0; i < 7; i++) { y = q[Math.floor(i * 4 / 7)]; a = k[(i + 1) % 7]; x.fillStyle = [light, col, dark, dark, col, light, extra][i]; x.beginPath(); x.moveTo(k[i][0], k[i][1]); x.lineTo(a[0], a[1]); x.lineTo(y[0], y[1]); x.fill(); } x.fillStyle = light; x.beginPath(); q.forEach(function (p) { x.lineTo(p[0], p[1]); }); x.fill(); k.forEach(function (p, n) { var e = q[Math.floor(n * 4 / 7)]; line(extra, 1.4, [p, e]); }); line(extra, 1.6, q.concat([q[0]])); }
    else if (model === 9) { for (i = 0; i < 7; i++) blob(rnd() * z, rnd() * z, 8 + rnd() * 9, dark, 1.4); late = function () { rnd = dice(31); var hub = [[38, 44], [70, 36], [60, 70], [34, 78], [82, 64]]; line(extra, 1, hub); hub.forEach(function (h) { for (i = 0; i < 13; i++) { a = rnd() * 6.28; k = rnd() * rnd() * 15; blob(h[0] + Math.cos(a) * k, h[1] + Math.sin(a) * k, 1.3 + rnd() * 1.6, light); } blob(h[0], h[1], 4, extra); }); }; }
    else if (model === 10) { x.save(); x.translate(m, m); x.rotate(-0.7); x.translate(-m, -m); for (i = 0; i < 5; i++) band(12 + i * 19, 9, i === 2 ? extra : dark, 8); x.restore(); }
    else if (model === 11) { q = x.createRadialGradient(m, m, 0, m, m, rad); q.addColorStop(0, light); q.addColorStop(0.5, col); q.addColorStop(1, dark); x.fillStyle = q; x.fillRect(0, 0, z, z); late = function () { rnd = dice(9); for (i = 0; i < 90; i++) { k = rnd(); a = (i % 2) * 3.1416 + k * 5; blob(m + Math.cos(a) * k * 40 + (rnd() - 0.5) * 6, m + Math.sin(a) * k * 26 + (rnd() - 0.5) * 6, 0.7 + rnd() * 1.3, i % 3 ? light : extra); } blob(m, m, 5, extra, 1.5); }; }
    else if (model === 12) { for (i = 0; i < 6; i++) blob(rnd() * z, rnd() * z, 9 + rnd() * 9, light, 1.7); for (i = 0; i < 4; i++) { y = 26 + i * 20; k = [[4, y], [28, y + 7], [44, y - 5], [64, y + 6], [84, y - 3], [110, y + 5]]; line(dark, 7 - i, k); line(extra, 2.6, k); } }
    else if (model === 13) { for (i = 0; i < 6; i++) for (k = 0; k < 6; k++) blob(14 + i * 18 + (k % 2) * 9, 14 + k * 17, 5.6, (i + k) % 3 ? light : extra); band(50, 3, dark, 8); band(60, 3, dark, 8); }
    else if (model === 14) { for (i = -1; i < 7; i++) for (k = -1; k < 8; k++) { var hx = 8 + i * 19 + (k % 2 ? 9.5 : 0), hy = 8 + k * 16.4; x.fillStyle = rnd() < 0.35 ? dark : rnd() < 0.2 ? extra === light ? light : tone(col, 0.25) : col; x.strokeStyle = light; x.lineWidth = 1.2; x.beginPath(); for (a = 0; a < 6; a++) x.lineTo(hx + Math.sin(a * 1.0472) * 9.8, hy + Math.cos(a * 1.0472) * 9.8); x.closePath(); x.fill(); x.stroke(); } late = function () { [[46, 41], [65, 74], [84, 41]].forEach(function (p) { blob(p[0], p[1], 4.5, light); blob(p[0], p[1], 2, extra); }); line(light, 2, [[46, 41], [55.5, 57.5], [65, 74]]); }; }
    else if (model === 15) { x.fillStyle = dark; x.fillRect(0, m, z, m); band(47, 15, light, 9); band(51, 3, extra, 9); for (i = 0; i < 5; i++) blob(24 + i * 17, 62 + (i % 2), 2, extra); blob(44, 28, 8, dark, 1.5); blob(74, 88, 7, col, 1.6); }
    else if (model === 16) { for (i = 0; i < 26; i++) { y = [rnd() * z, rnd() * z, 6 + rnd() * 6]; blob(y[0], y[1] + 2, y[2], dark); blob(y[0], y[1], y[2] * 0.85, i % 3 ? col : light); } for (i = 0; i < 17; i++) blob(rnd() * z, rnd() * z, 2 + rnd() * 2.2, extra); }
    else if (model === 17) { for (i = 0; i < 9; i++) { y = i * 14 - 4; k = [[-4, y]]; for (a = 0; a < 8; a++) k.push([a * 17, y + Math.sin(a * 1.1 + i * 1.7) * 10 + a * 2]); line(i % 3 === 0 ? extra : i % 3 === 1 ? light : dark, 2 + (i % 4) * 2, k); } }
    else if (model === 18) { for (i = 0; i < 7; i++) { a = (i - 3) / 3.4; x.strokeStyle = i % 2 ? light : dark; x.lineWidth = i % 2 ? 4 : 6; x.beginPath(); x.ellipse(m, m, Math.abs(a) * rad, rad + 2, 0, a < 0 ? 1.5708 : -1.5708, a < 0 ? 4.7124 : 1.5708); x.stroke(); } blob(m, 13, 5, extra, 2.4); blob(m, 99, 5, extra, 2.4); }
    else { for (i = 9; i > 0; i--) { x.strokeStyle = i % 2 ? light : dark; x.lineWidth = i % 2 ? 2.6 : 4.4; x.beginPath(); x.ellipse(50 + i * 0.7, 58, i * 6, i * 4.3, -0.35, 0.3 * i, 0.3 * i + 5.1); x.stroke(); } blob(50, 58, 4.4, extra, 1.3); }
    x.globalAlpha = 1;                                  // cel shading: flat steps of shade, a clean highlight, an ink line
    [[0.66, 0.26], [0.30, 0.5]].forEach(function (k) { x.fillStyle = 'rgba(38,16,104,' + k[1] + ')'; x.beginPath(); x.arc(m, m, rad + 3, 0, 6.2832); x.arc(m + rad * k[0], m, rad * 1.12, 0, 6.2832, true); x.fill('evenodd'); });
    if (late) late();
    x.fillStyle = 'rgba(255,255,255,.92)'; x.beginPath(); x.ellipse(m + rad * 0.52, m - rad * 0.38, 9, 5, 0.9, 0, 6.2832); x.fill(); x.beginPath(); x.arc(m + rad * 0.72, m - rad * 0.08, 2.6, 0, 6.2832); x.fill();
    x.restore(); x.strokeStyle = '#1b1145'; x.lineWidth = 7; x.beginPath(); x.arc(m, m, rad, 0, 6.2832); x.stroke();
    x.strokeStyle = tone(halo, 0.3); x.lineWidth = 2; x.beginPath(); x.arc(m, m, rad + 4.5, -1.1, 1.1); x.stroke(); return art[key] = c;
  }
  function sun() {
    if (art.sun) return art.sun;
    var z = 128, m = 64, c = canvas(z), x = c.getContext('2d');
    [[62, '#ff8a4c'], [56, '#ffc23d'], [46, '#ffe36b'], [34, '#fff6c2'], [22, '#ffffff']].forEach(function (k) { x.fillStyle = k[1]; x.beginPath(); x.arc(m, m, k[0], 0, 6.2832); x.fill(); });
    return art.sun = c;
  }
  function corona(n) {   // two of these turn against each other, which makes the light shimmer
    var key = 'c' + n; if (art[key]) return art[key];
    var z = 256, m = 128, c = canvas(z), x = c.getContext('2d'), rnd = dice(n * 71 + 5), q, i;
    if (!n) { q = x.createRadialGradient(m, m, 0, m, m, m); q.addColorStop(0, 'rgba(255,220,140,.8)'); q.addColorStop(0.38, 'rgba(255,170,90,.5)'); q.addColorStop(0.39, 'rgba(255,130,120,.3)'); q.addColorStop(0.6, 'rgba(255,110,150,.2)'); q.addColorStop(0.61, 'rgba(255,110,170,.1)'); q.addColorStop(1, 'rgba(255,110,190,0)'); x.fillStyle = q; x.fillRect(0, 0, z, z); return art[key] = c; }
    x.translate(m, m); var rays = n === 1 ? 12 : 8; for (i = 0; i < rays; i++) { var a = i * 6.2832 / rays, l = (i % 2 ? 74 : 116) * (n === 1 ? 1 : 0.86), w = n === 1 ? 0.085 : 0.12; x.fillStyle = n === 1 ? 'rgba(255,226,140,.5)' : 'rgba(255,150,170,.34)'; x.beginPath(); x.moveTo(Math.cos(a - w) * 36, Math.sin(a - w) * 36); x.lineTo(Math.cos(a) * l, Math.sin(a) * l); x.lineTo(Math.cos(a + w) * 36, Math.sin(a + w) * 36); x.fill(); }
    return art[key] = c;
  }
  function bodies() {   // the best linked notes are suns, the next ones planets; a note edited in the last day wears a ring
    if (!N) return;
    var by = [], i, suns; for (i = 0; i < N; i++) by.push(i);
    var was0 = function (i) { return ORBITS && HOME[i] && HOME[i].sun ? D[i] * (HOME[i].q === undefined ? 1.25 : 1.12) : D[i]; }; by.sort(function (a, b) { return was0(b) - was0(a) || a - b; }); BODY = {}; ORDER = []; var worlds = [], used = [], most, w;
    suns = by.slice(0, ORBITS ? 7 : 6).filter(function (i) { return D[i] >= 12; });
    suns.forEach(function (i, n) { BODY[i] = { i: i, sun: 1, r: !ORBITS ? 6.5 + Math.min(Math.sqrt(D[i]), 16) * 0.5 : n ? 5 + Math.min(Math.sqrt(D[i]), 16) * 0.26 : 21, seed: n, giant: ORBITS && !n }; });
    by.slice(suns.length, 90).forEach(function (i) { if (D[i] >= 5) BODY[i] = { i: i, r: 2.3 + Math.min(Math.sqrt(D[i]), 9) * 0.42 }; });
    for (i in NEW) if (+i < N) { i = +i; if (!BODY[i]) BODY[i] = { i: i, r: 2.7 + Math.min(Math.sqrt(D[i]), 6) * 0.3 }; BODY[i].ring = 1; }
    for (i in BODY) {
      var b = BODY[i], best = 1e18; b.tilt = (b.i * 37 % 100) / 100 - 0.75; ORDER.push(b); if (b.sun) continue;
      worlds.push(b); b.h = K ? K[b.i] : b.i * 151 % 256; b.r *= 1.08 + (b.h >> 3 & 7) * 0.07; b.moon = b.h % 5 === 2 && !b.ring;

      suns.forEach(function (q) { var a = P[q * 3] - P[b.i * 3], c = P[q * 3 + 1] - P[b.i * 3 + 1], d = P[q * 3 + 2] - P[b.i * 3 + 2], e = a * a + c * c + d * d; if (e < best) { best = e; b.lit = q; } });
    }
    if (!Q || Q.length !== P.length) { Q = new Float32Array(P); }
    if (ORBITS) settle(suns);
    prepare(); most = Math.ceil(worlds.length / WORLDS.length); worlds.sort(function (a, b) { return a.h - b.h || a.i - b.i; }).forEach(function (b) {
      w = b.h % WORLDS.length; while ((used[w] || 0) >= most) w = (w + 7) % WORLDS.length;
      used[w] = (used[w] || 0) + 1; b.pic = planet(w, used[w] % 2, PAL[G[b.i] % PAL.length]);
    });
    shapes();
  }
  // ---- the motion: the best linked note is the giant in the middle. The other suns go round it, and planets go round every sun.
  // Each solar system has room of its own, and its planets share a few round paths in one plane, so paths never cross.
  // Everything follows from one clock, so a trail is simply where a planet was a moment ago.
  var Q = null, era = 0, pace = 1, HOME = {}, BACK = {}, view = null, LANES = 4, TIP = 0.16, AROUND = 0.05, GL = null, DARK = null, SEATS = 0;
  function settle(suns) {             // who goes round whom, and on which path
    var now = {}, by = {}, spots = [], n = suns.length, m1 = n - 1, seats = m1 + (HOLES && n ? 1 : 0), wide = R * 0.6, i, x, z, reach = [], u0 = Math.max(0.75, Math.min(W, H) / 420);
    suns.forEach(function (q) { by[q] = []; });
    var small = seats > 1 ? Math.min(R * 0.25, wide * Math.sin(Math.PI / seats) * 0.88) : seats * R * 0.2, kept = seats === SEATS && suns.every(function (q, k) { var h = HOME[q]; return h && h.sun && (k ? h.q === suns[0] && Math.abs(h.a - wide) < R * 0.05 : h.q === undefined); });
    var turn = suns.slice(1).map(function (q) { var from = HOME[q] ? Q : P; return [Math.atan2(from[q * 3 + 2], from[q * 3]), q]; }).sort(function (a, b) { return a[0] - b[0]; }), place = {};
    turn.forEach(function (t, k) { place[t[1]] = turn[0][0] + k * 6.2832 / seats; });
    if (!HOLES || !n) DARK = null; else if (!DARK || !kept) DARK = { a: wide, p: (m1 ? turn[0][0] : 1) + m1 * 6.2832 / Math.max(1, seats) + era * AROUND, v: AROUND, q: suns[0], born: DARK ? era : -1e9, from: DARK ? [DARK.x, DARK.y, DARK.z] : [0, 0, 0], x: 0, y: 0, z: 0 };       // the black hole has a seat among the suns
    if (DARK) { DARK.a = wide; DARK.q = suns[0]; } SEATS = seats;
    suns.forEach(function (q, k) {
      var h = HOME[q]; if (!h || !h.sun || !kept) h = { sun: 1, born: era > 0 ? era : -1e9, from: [Q[q * 3], Q[q * 3 + 1], Q[q * 3 + 2]] };
      if (k) { if (!kept) h.p = place[q] + era * AROUND; h.q = suns[0]; h.a = wide; h.v = AROUND; } h.rings = []; now[q] = h; reach.push(k ? small : seats > 0 ? wide - small - R * 0.04 : R * 0.42);
      x = k ? h.p - era * AROUND : 0; spots.push(k ? [Math.cos(x) * wide, 0, Math.sin(x) * wide] : [0, 0, 0]);
    });
    // each planet to the nearest sun that still has room
    var all = ORDER.filter(function (b) { return !b.sun && n; }), room = Math.ceil(all.length / (n || 1) * 1.12) + 1;
    all.forEach(function (b) {
      b.far = suns.map(function (q, m) { x = P[b.i * 3] - spots[m][0]; z = P[b.i * 3 + 2] - spots[m][2]; return [x * x + z * z, q]; }).sort(function (a, c) { return a[0] - c[0]; });
      var o = HOME[b.i]; if (o && !o.sun && by[o.q]) { by[o.q].push(b); b.home = o; } else b.home = null;
    });
    all.filter(function (b) { return !b.home; }).sort(function (a, b) { return a.far[0][0] - b.far[0][0] || a.i - b.i; }).forEach(function (b) {
      for (var m = 0; m < n && by[b.far[m][1]].length >= room; m++) { /* full */ } by[b.lit = b.far[Math.min(m, n - 1)][1]].push(b);
    });
    suns.forEach(function (q, at) {
      var list = by[q], far = reach[at], low = Math.min(BODY[q].r * (at ? 2 : 1.75) * u0 / FIT, far * 0.72), lanes = [], fresh = list.filter(function (b) { return !b.home; }), used = Math.max(1, Math.min(LANES, Math.ceil(list.length / 3))), sum = 0, m, left = fresh.length;
      for (m = 0; m < used; m++) { lanes.push({ a: used > 1 ? low + (far - low) * m / (used - 1) : (low + far) / 2, b: [] }); sum += lanes[m].a; }
      list.forEach(function (b) { if (b.home) { b.home.lane = Math.min(b.home.lane, used - 1); lanes[b.home.lane].b.push(b); } });
      fresh.forEach(function (b) {                        // the emptiest path for its length
        for (var best = 0, m = 1; m < used; m++) if ((lanes[m].b.length + 1) / lanes[m].a < (lanes[best].b.length + 1) / lanes[best].a - 1e-9) best = m;
        b.home = { q: q, lane: best, born: era > 0 ? era : -1e9, from: [Q[b.i * 3], Q[b.i * 3 + 1], Q[b.i * 3 + 2]], p: null }; lanes[best].b.push(b);
      });
      now[q].rings = lanes.filter(function (l) { return l.b.length; }).map(function (l) { return l.a; }); if (!at && seats > 0) now[q].rings.push(wide);
      lanes.forEach(function (l, m) {
        var v = 6.2832 / (15 * Math.pow(l.a / (R * 0.12), 1.15)), old = l.b.filter(function (b) { return b.home.p !== null; }).map(function (b) { return b.home.p; });      // farther out is slower
        l.b.forEach(function (b, k) {
          var h = b.home; b.lit = q; h.a = l.a; now[b.i] = h;
          if (h.v !== undefined && Math.abs(h.v - v) > 1e-9) h.p += era * (v - h.v); h.v = v; if (h.p !== null) return;
          if (!old.length || old.even) { old.even = 1; h.p = m * 2.4 + q + k * 6.2832 / l.b.length + era * v; return; }       // evenly round the path
          var ps = old.map(function (p) { return ((p % 6.2832) + 6.2832) % 6.2832; }).sort(function (a, c) { return a - c; }), gap = 0, best = 0;
          ps.forEach(function (p, e) { var g = (e + 1 < ps.length ? ps[e + 1] : ps[0] + 6.2832) - p; if (g > gap) { gap = g; best = p + g / 2; } }); h.p = best; old.push(best);
        });
      });
    });
    HOME = now; ORDER.forEach(function (b) { b.home = HOME[b.i]; });
    for (var m = 0; m < N; m++) if (HOME[m]) delete BACK[m]; else if (!BACK[m] && (Q[m * 3] !== P[m * 3] || Q[m * 3 + 2] !== P[m * 3 + 2])) BACK[m] = { t: era, from: [Q[m * 3], Q[m * 3 + 1], Q[m * 3 + 2]] };
  }
  var spotX = 0, spotY = 0, spotZ = 0, SC = Math.cos(TIP), SS = Math.sin(TIP);
  function blend(h, t) {              // a note that has just become a sun or a planet drifts to its path
    var k = (t - h.born) / 5; if (k >= 1) return; k = k < 0 ? 0 : k * k * (3 - 2 * k);
    spotX = h.from[0] + (spotX - h.from[0]) * k; spotY = h.from[1] + (spotY - h.from[1]) * k; spotZ = h.from[2] + (spotZ - h.from[2]) * k;
  }
  function round(h, t) { var p = h.p - t * h.v, c = Math.cos(p) * h.a, s = Math.sin(p) * h.a; spotX += c * SC; spotY += c * SS; spotZ += s; }
  function where(i, h, t) {           // the place of a sun or planet at time t
    if (h.q === undefined) { spotX = 0; spotY = Math.sin(t * 0.09) * R * 0.012; spotZ = 0; } else { where(h.q, HOME[h.q], t); round(h, t); }
    blend(h, t);
  }
  function travel(dt) {
    if (!ORBITS) return;
    pace += (tempo() - pace) * Math.min(1, dt / (tempo() ? 260 : 70)); era += dt / 1000 * pace;
    for (var m in BACK) {              // no longer a planet: it glides home and is a star again
      var o = BACK[m], k = (era - o.t) / 5, j; if (k >= 1 || !(m < N)) { delete BACK[m]; k = 1; if (!(m < N)) continue; }
      k = k * k * (3 - 2 * k); for (j = 0; j < 3; j++) Q[m * 3 + j] = o.from[j] + (P[m * 3 + j] - o.from[j]) * k;
    }
    for (var n = 0; n < ORDER.length; n++) { var b = ORDER[n]; if (!b.home) continue; where(b.i, b.home, era); Q[b.i * 3] = spotX; Q[b.i * 3 + 1] = spotY; Q[b.i * 3 + 2] = spotZ; }
    if (DARK && HOME[DARK.q]) { where(-1, DARK, era); DARK.x = spotX; DARK.y = spotY; DARK.z = spotZ; }
  }
  var flatX = 0, flatY = 0, flatK = 0, ONE = { a: 0, p: 0, v: 0 };
  function flat(x, y, z) {            // from the galaxy to the screen
    var v = view; x -= cam[0]; y -= cam[1]; z -= cam[2];
    var z1 = z * v.cy - x * v.sy, deep = v.eye - (z1 * v.cp + y * v.sp) / R; flatK = deep < 0.08 ? 0 : 3.1 / Math.max(deep, 0.05);
    flatX = W / 2 + (x * v.cy + z * v.sy) * v.unit * flatK; flatY = v.my - (y * v.cp - z1 * v.sp) * v.unit * flatK;
  }
  function trails(u, lens) {          // a soft light behind each planet on its path, and behind each sun the way it came
    if (!ORBITS || GL) return;
    g.globalCompositeOperation = 'lighter'; g.lineCap = 'butt'; g.lineJoin = 'round';
    for (var c = 0; c < ORDER.length; c++) {              // the paths themselves, very faint
      var w = ORDER[c], o = w.home, e, q; if (!w.sun || !o || !S[w.i * 3 + 2] || S[w.i * 3 + 2] > 9) continue;
      g.strokeStyle = '#a9b4ff'; g.lineWidth = Math.max(0.6, 0.8 * u); g.globalAlpha = 0.17 * Math.min(1, (era - o.born) / 5) * (1 - 0.35 * lens); g.beginPath();
      for (e = 0; e < o.rings.length; e++) for (q = 0; q <= 48; q++) {
        spotX = Q[w.i * 3]; spotY = Q[w.i * 3 + 1]; spotZ = Q[w.i * 3 + 2]; ONE.a = o.rings[e]; ONE.p = q * 0.1309; round(ONE, 0); flat(spotX, spotY, spotZ);
        if (!flatK) q = 49; else if (q) g.lineTo(flatX, flatY); else g.moveTo(flatX, flatY);
      }
      g.stroke();
    }
    for (var n = 0; n < ORDER.length && quality < 3; n++) {
      var b = ORDER[n], h = b.home, k = S[b.i * 3 + 2]; if (!h || b.gulp || !k || k > 12 || era - h.born < 5) continue;
      var x = S[b.i * 3], y = S[b.i * 3 + 1], r = b.r * u * (k > 1 ? Math.pow(k, 0.8) : k), wide = h.sun ? 0 : h.a * view.unit * k * 2 + 40; if (x < -wide || y < -wide || x > W + wide || y > H + wide) continue;
      var close = Math.max(0, Math.min(1, (k - 1.3) / 1.6)), parts = 4, each = 3, m, j, t, px = x, py = y, fade = (lit && !lit[b.i] ? 1 - 0.5 * lens : 1) * (k > 6 ? 1 - (k - 6) / 6 : 1), sx = h.sun ? 0 : Q[h.q * 3], sy = h.sun ? 0 : Q[h.q * 3 + 1], sz = h.sun ? 0 : Q[h.q * 3 + 2];
      g.strokeStyle = h.sun ? '#ffb27a' : PAL[G[b.i] % PAL.length];
      for (m = 0; m < parts; m++) {
        g.globalAlpha = (h.sun ? 0.3 : 0.34 + 0.14 * close) * fade * Math.pow(1 - m / parts, 1.4); g.lineWidth = Math.max(0.6, Math.min(r * (h.sun ? 0.8 : 0.3), h.sun ? 14 * u : 5 * u) * (1 - m / parts)); g.beginPath(); g.moveTo(px, py);
        for (j = 1; j <= each; j++) {
          t = (m * each + j) / (parts * each);
          if (h.sun) where(b.i, h, era - 11 * t); else { spotX = sx; spotY = sy; spotZ = sz; round(h, era - 1.4 * t / h.v); }
          flat(spotX, spotY, spotZ); if (!flatK) break; g.lineTo(px = flatX, py = flatY);
        }
        g.stroke(); if (!flatK) break;
      }
    }
    g.globalAlpha = 1; g.globalCompositeOperation = 'source-over'; g.lineCap = 'butt'; g.lineJoin = 'miter';
  }
  // ---- stars, links, orbits and trails, drawn by the graphics chip. It works out every place itself, so 60 frames a second
  // stay easy. Where there is no such chip (or it gives up), the same things are drawn on the normal canvas instead.
  function layer() {
    var c = doc.createElement('canvas'), e = null, need = 'attribute vec4 A,B,C;attribute float Y;uniform vec4 S,T,V;uniform vec3 M;uniform vec2 U;uniform vec4 N;varying vec4 q;varying vec2 z;'
      + 'vec3 at(vec3 p){p-=M;float d=p.z*T.y-p.x*T.x,e=V.x-(d*T.w+p.y*T.z)/V.w,k=e<.08?0.:3.1/max(e,.05);vec2 o=vec2(S.x*.5+(p.x*T.y+p.z*T.x)*V.y*k,V.z-(p.y*T.w-d*T.z)*V.y*k)-N.xy;'
      + 'float l=max(length(o),.01),b=l/max(N.z,.01);if(N.z>0.&&b<7.&&k<N.w*1.12)o*=mix((1.+sqrt(1.+4./(b*b)))*.5,1.,smoothstep(3.,7.,b));return vec3(o+N.xy,k);}'      // light from behind the black hole bends round it
      + 'void put(vec2 p){gl_Position=vec4(p.x/S.x*2.-1.,1.-p.y/S.y*2.,0.,1.);}void gone(){gl_Position=vec4(3.,3.,3.,1.);}';
    var rim = 'precision mediump float;varying vec4 q;varying vec2 z;uniform vec4 F;float rim(){vec2 p=gl_FragCoord.xy/F.z,r=clamp(min(p,F.xy-p)/F.w,0.,1.);return r.x*r.y;}', line = 'float d=abs(z.x),a=clamp(z.y+.5-d,0.,1.)*min(1.,z.y*2.)*rim();gl_FragColor=vec4(q.rgb,1.)*(q.a*a);';
    try { e = c.getContext('webgl', { alpha: true, premultipliedAlpha: true, antialias: false, depth: false, stencil: false }); } catch (_) { /* none */ }
    if (!e || !e.getExtension('EXT_blend_minmax')) return null;
    function make(v, f) {
      var p = e.createProgram(), n = {}; [[e.VERTEX_SHADER, need + v], [e.FRAGMENT_SHADER, rim + f]].forEach(function (s) { var x = e.createShader(s[0]); e.shaderSource(x, s[1]); e.compileShader(x); e.attachShader(p, x); });
      ['A', 'B', 'C', 'Y'].forEach(function (a, i) { e.bindAttribLocation(p, i, a); }); e.linkProgram(p); if (!e.getProgramParameter(p, e.LINK_STATUS)) throw new Error(e.getProgramInfoLog(p) || 'link');
      ['S', 'T', 'V', 'M', 'U', 'O', 'E', 'I', 'F', 'N', 'J'].forEach(function (u) { n[u] = e.getUniformLocation(p, u); }); return { p: p, u: n };
    }
    var star, link, path, dark, data = null, quad = e.createBuffer(), sky0 = null, stars = e.createBuffer(), links = e.createBuffer(), paths = e.createBuffer(), starLit = e.createBuffer(), pathLit = e.createBuffer(), corners = e.createBuffer(), steps = e.createBuffer(),
      dotA = null, wireA = null, wireOf = [], arcs = [], litA = null, litB = null, room = 0, many = 0, lines = 0, groups = [], glide = 0;
    try {
      star = make('uniform float E;void main(){vec3 p=at(A.xyz);float k=p.z;if(k==0.){gone();return;}float m=E+(1.-E)*clamp((k-1.2)/3.,0.,1.),s=A.w*(k>1.?sqrt(k):k)*U.x*1.35*max(m,.55)*1.142857;'
        + 'q=vec4(0.,0.,0.,min(1.,.45+(k-.75)*.9)*(k>9.?max(0.,1.-(k-9.)/28.):1.)*(Y>.5?1.:1.-.45*U.y)*m);z=vec2((B.x+B.y+.5)/16.,B.z+.5);put(p.xy+vec2(B.y,B.z)*s);}', 'uniform sampler2D I;void main(){gl_FragColor=texture2D(I,z,-.7)*(q.a*rim());}');
      link = make('void main(){vec3 a=at(A.xyz),b=at(B.xyz);if(a.z==0.||b.z==0.){gone();return;}vec2 d=b.xy-a.xy;d/=max(length(d),.001);float h=.35*S.z;z=vec2(B.w*(h+.6),h);q=vec4(.7686,.6902,1.,U.x);put((A.w>.5?b.xy:a.xy)+vec2(-d.y,d.x)*B.w*(h+.6)/S.z);}', 'void main(){' + line + '}');
      // A: radius, start, speed, born   B: how far along, side, size, how long   C: colour, what it is (0 orbit, 1 trail, 2 the wake of a sun)   Y: shown
      path = make('uniform vec4 O;uniform vec2 E;vec3 go(float t){float w=A.y-A.z*O.w+B.w*t,c=cos(w)*A.x;return at(O.xyz+vec3(c*E.x,c*E.y,sin(w)*A.x));}void main(){vec3 p=go(B.x),a=go(B.x-.02),b=go(B.x+.02);if(p.z*a.z*b.z==0.){gone();return;}float k=p.z,f=1.-B.x,r=B.z*U.x*(k>1.?pow(k,.8):k),w,o;'
        + 'float g=clamp((O.w-A.w)/5.,0.,1.);if(C.w<.5){w=max(.6,.8*U.x);o=.17*g*(1.-.35*U.y)*clamp(3.-k/4.,0.,1.);}else{g=step(1.,g)*clamp((O.w-A.w-5.)/2.,0.,1.);if(C.w<1.5){w=max(.6,min(r*.3,5.*U.x)*f);o=.34+.14*clamp((k-1.3)/1.6,0.,1.);}else{w=min(r*.8,14.*U.x)*f;o=.3;}'
        + 'o*=g*pow(f,1.4)*(k>6.?max(0.,1.-(k-6.)/6.):1.)*(Y<.25?0.:Y<.75?1.-.5*U.y:1.);}vec2 d=b.xy-a.xy;d/=max(length(d),.001);float h=w*.5*S.z;z=vec2(B.y*(h+.6),h);q=vec4(C.rgb,o);put(p.xy+vec2(-d.y,d.x)*B.y*(h+.6)/S.z);}', 'void main(){' + line + '}');
      // the black hole: the traced rays say which bit of the disc each point shows, so here the disc can really turn
      dark = make('uniform vec4 O;void main(){vec2 p=A.xy*O.z*1.5,c=vec2(cos(O.w),sin(O.w));z=A.xy*1.5;q=vec4(0.);put(O.xy+vec2(p.x*c.x-p.y*c.y,p.x*c.y+p.y*c.x));}',
        '\n#ifdef GL_FRAGMENT_PRECISION_HIGH\nprecision highp float;\n#endif\nuniform sampler2D I,J;uniform vec4 E;vec4 disc(vec4 h){if(h.a<.35)return vec4(0.);float d=h.r*8.+2.,o=clamp((d-2.6)/6.8,0.,1.),m=min(1.,o*1.6),u=max(0.,o*1.6-1.)/.6;vec2 c=h.gb*2.-1.;float a=atan(c.y,c.x),'
        + 's1=sin(d*7.3+sin(d*2.1)*1.6),s2=sin(a*2.+d*3.4+E.x),s3=sin(a*5.-d*4.4+E.y),s4=sin(a*9.+d*9.+E.z),w=.62+.16*s1+.17*smoothstep(-.35,.35,s2+s1*.5)+.16*smoothstep(-.2,.2,s3*s2)-.2*smoothstep(.55,.75,s4*s1),l=min(1.,o*12.)*pow(1.-o,.75)*w*1.7*(1.+.34*c.x)*E.w*smoothstep(.35,.85,h.a);'
        + 'l=clamp(l,0.,1.);return vec4(vec3(1.,.98-.275*m-.337*u,.894-.494*m+.055*u)*l,l);}void main(){vec2 p=z,s=p*.5+.5;float b=length(p)*10.4,n=1.-smoothstep(2.5,2.68,b);vec4 x=vec4(0.),y=vec4(0.);'
        + 'if(max(abs(p.x),abs(p.y))<.995){x=disc(texture2D(I,s));x+=x*(1.-x.a);if(x.a<1.&&b>2.72)y=disc(texture2D(J,s))*smoothstep(2.72,2.95,b);}y=mix(y,vec4(.02,.012,.05,1.),n);vec4 r=x+y*(1.-x.a);float g=exp(-abs(b-2.62)*9.);r+=vec4(1.,.93,.8,1.)*g*.9*(1.-x.a*.8);'
        + 'float f=exp(-length(p*vec2(1.,2.1))*2.6)*.42*E.w*(1.-n)*clamp((1.45-length(p))*4.,0.,1.);r+=vec4(1.,.52,.26,.55)*f*(1.-r.a);gl_FragColor=min(r,1.)*rim();}');
      e.bindBuffer(e.ARRAY_BUFFER, quad); e.bufferData(e.ARRAY_BUFFER, new Float32Array([-1, -0.74, 0, 0, 1, -0.74, 0, 0, -1, 0.74, 0, 0, 1, 0.74, 0, 0]), e.STATIC_DRAW);
      // the ten star pictures side by side
      var t = doc.createElement('canvas'), x; t.width = 2048; t.height = 128; x = t.getContext('2d'); PAL.forEach(function (p, i) { x.drawImage(twinkle(p), i * 128 + 8, 8, 112, 112); });
      e.bindTexture(e.TEXTURE_2D, sky0 = e.createTexture()); e.pixelStorei(e.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true); e.texImage2D(e.TEXTURE_2D, 0, e.RGBA, e.RGBA, e.UNSIGNED_BYTE, t); e.generateMipmap(e.TEXTURE_2D);
      e.texParameteri(e.TEXTURE_2D, e.TEXTURE_MIN_FILTER, e.LINEAR_MIPMAP_LINEAR); e.texParameteri(e.TEXTURE_2D, e.TEXTURE_WRAP_S, e.CLAMP_TO_EDGE); e.texParameteri(e.TEXTURE_2D, e.TEXTURE_WRAP_T, e.CLAMP_TO_EDGE);
    } catch (err) { console.log('graphics chip not used: ' + err.message); return null; }
    e.enableVertexAttribArray(0); e.enable(e.BLEND);
    c.addEventListener('webglcontextlost', function () { if (GL === me) GL = null; c.style.display = 'none'; });
    cv.parentNode.insertBefore(c, cv);
    var CX = [-0.5, 0.5, -0.5, 0.5], CY = [-0.5, -0.5, 0.5, 0.5], FULL = 16383;      // four corners each; one list of corners can name 65,532 of them
    function fill(b, a) { e.bindBuffer(e.ARRAY_BUFFER, b); e.bufferData(e.ARRAY_BUFFER, a, e.DYNAMIC_DRAW); }
    function again0(b, a) { e.bindBuffer(e.ARRAY_BUFFER, b); e.bufferSubData(e.ARRAY_BUFFER, 0, a); }
    var on = [true, false, false, false];
    function use(b, bytes, n, from, flags) {
      e.bindBuffer(e.ARRAY_BUFFER, b); for (var i = 0; i < 3; i++) { if (on[i] !== i < n) { on[i] = i < n; e[on[i] ? 'enableVertexAttribArray' : 'disableVertexAttribArray'](i); } if (on[i]) e.vertexAttribPointer(i, 4, e.FLOAT, false, bytes, (from || 0) * bytes + i * 16); }
      if (on[3] !== !!flags) { on[3] = !!flags; e[on[3] ? 'enableVertexAttribArray' : 'disableVertexAttribArray'](3); } if (flags) { e.bindBuffer(e.ARRAY_BUFFER, flags); e.vertexAttribPointer(3, 1, e.UNSIGNED_BYTE, true, 1, from || 0); }
    }
    function fours(b, n, flags) {     // draws n four-cornered things
      e.bindBuffer(e.ELEMENT_ARRAY_BUFFER, corners); var most = Math.min(n, FULL), i, k;
      if (room < most) { room = most; var a = new Uint16Array(room * 6); for (i = k = 0; i < room; i++) { a[k++] = i * 4; a[k++] = i * 4 + 1; a[k++] = i * 4 + 2; a[k++] = i * 4 + 2; a[k++] = i * 4 + 1; a[k++] = i * 4 + 3; } e.bufferData(e.ELEMENT_ARRAY_BUFFER, a, e.STATIC_DRAW); }
      for (i = 0; i < n; i += FULL) { use(b, 32, 2, i * 4, flags); e.drawElements(e.TRIANGLES, Math.min(n - i, FULL) * 6, e.UNSIGNED_SHORT, 0); }
    }
    function rgb(h) { var n = parseInt(h.slice(1), 16); return [(n >> 16) / 255, (n >> 8 & 255) / 255, (n & 255) / 255]; }
    function dots() {                 // the stars
      var n = PLAIN && SPR.length ? SPR[SPR.length - 1].to : 0, a = dotA && dotA.length === n * 32 ? dotA : new Float32Array(n * 32), w = 0, f, m, v, i;
      for (f = 0; f < SPR.length; f++) for (m = SPR[f].from; m < SPR[f].to; m++) for (i = PLAIN[m], v = 0; v < 4; v++) { a[w++] = Q[i * 3]; a[w++] = Q[i * 3 + 1]; a[w++] = Q[i * 3 + 2]; a[w++] = SIZE[i]; a[w++] = SPR[f].c; a[w++] = CX[v]; a[w++] = CY[v]; a[w++] = 0; }
      if (a === dotA) again0(stars, a); else fill(stars, dotA = a); many = n;
    }
    function wires() {
      var a = wireA && wireA.length === L.length * 16 ? wireA : wireA = new Float32Array(L.length * 16), w = 0, i, v; lines = 0; wireOf = [];
      for (i = 0; i < L.length; i += 2) { var x = L[i], y = L[i + 1]; if (HOME[x] || HOME[y]) continue; for (v = 0; v < 4; v++) { a[w++] = Q[x * 3]; a[w++] = Q[x * 3 + 1]; a[w++] = Q[x * 3 + 2]; a[w++] = v & 1; a[w++] = Q[y * 3]; a[w++] = Q[y * 3 + 1]; a[w++] = Q[y * 3 + 2]; a[w++] = v < 2 ? -1 : 1; } wireOf.push(i); lines++; }
      fill(links, a.subarray(0, w));
    }
    function drift() {                // only the few stars on their way home, and their links
      var m, i, j, v, w; for (m = 0; m < many; m++) if (BACK[j = PLAIN[m]]) for (v = 0; v < 4; v++) { w = m * 32 + v * 8; dotA[w] = Q[j * 3]; dotA[w + 1] = Q[j * 3 + 1]; dotA[w + 2] = Q[j * 3 + 2]; }
      for (m = 0; m < lines; m++) for (i = 0; i < 2; i++) if (BACK[j = L[wireOf[m] + i]]) for (v = 0; v < 4; v++) { w = m * 32 + v * 8 + i * 4; wireA[w] = Q[j * 3]; wireA[w + 1] = Q[j * 3 + 1]; wireA[w + 2] = Q[j * 3 + 2]; }
      again0(stars, dotA); again0(links, wireA.subarray(0, lines * 32));
    }
    function rounds() {               // orbits, trails and wakes, by the sun they belong to
      var by = {}, n = 0, m = 0, w = 0, k = 0, q, a, x; groups = []; arcs = [];
      function arc(q, h, r, moves, size, b, col, kind, span, parts) { (by[q] = by[q] || []).push({ h: h, r: r, m: moves, size: size, b: b, c: rgb(col), kind: kind, span: span, parts: parts }); n += parts * 2 + 2; m += parts * 6; }
      ORDER.forEach(function (b) {
        var h = b.home; if (!h) return;
        if (h.sun) { h.rings.forEach(function (r) { arc(b.i, h, r, 0, 0, null, '#a9b4ff', 0, 6.2832, 72); }); if (h.q !== undefined) arc(h.q, h, h.a, 1, b.r, b, '#ffb27a', 2, 0.55, 12); }
        else arc(h.q, h, h.a, 1, b.r, b, PAL[G[b.i] % PAL.length], 1, 1.4, 14);
      });
      a = new Float32Array(n * 12); x = new Uint16Array(m); n = 0;
      for (q in by) {
        var first = k; by[q].forEach(function (o) {
          o.at = n; arcs.push(o);
          for (var p = 0; p <= o.parts; p++) for (var v = -1; v < 2; v += 2) { a[w++] = o.r; a[w++] = o.m ? o.h.p : 0; a[w++] = o.m ? o.h.v : 0; a[w++] = o.h.born; a[w++] = p / o.parts; a[w++] = v; a[w++] = o.size; a[w++] = o.span; a[w++] = o.c[0]; a[w++] = o.c[1]; a[w++] = o.c[2]; a[w++] = o.kind; if (p < o.parts && v < 0) { x[k++] = n; x[k++] = n + 1; x[k++] = n + 2; x[k++] = n + 2; x[k++] = n + 1; x[k++] = n + 3; } n++; }
        });
        groups.push({ q: +q, first: first * 2, count: k - first });
      }
      litB = new Uint8Array(n); fill(paths, a); e.bindBuffer(e.ELEMENT_ARRAY_BUFFER, steps); e.bufferData(e.ELEMENT_ARRAY_BUFFER, x, e.DYNAMIC_DRAW);
    }
    function flags() {                // what is lit, dimmed or being eaten: this changes often, so it is all that is sent again
      if (!litB) return; if (!litA || litA.length !== many * 4) litA = new Uint8Array(many * 4); var m, o, v;
      for (m = 0; m < many; m++) { v = LIT && !LIT[PLAIN[m]] ? 0 : 255; o = m * 4; litA[o] = litA[o + 1] = litA[o + 2] = litA[o + 3] = v; }
      for (m = 0; m < arcs.length; m++) { o = arcs[m]; v = !o.b ? 255 : o.kind === 1 && o.b.gulp ? 0 : lit && !lit[o.b.i] ? 128 : 255; litB.fill(v, o.at, o.at + o.parts * 2 + 2); }
      fill(starLit, litA); fill(pathLit, litB);
    }
    var dk = null;
    function set(s, u, lens) {
      e.useProgram(s.p); e.uniform4f(s.u.S, W, H, dpr, 0); e.uniform4f(s.u.F, W, H, dpr, Math.min(W, H) * 0.03); e.uniform4f(s.u.T, view.sy, view.cy, view.sp, view.cp); e.uniform4f(s.u.V, view.eye, view.unit, view.my, R); e.uniform3f(s.u.M, cam[0], cam[1], cam[2]); e.uniform2f(s.u.U, u, lens); e.uniform4f(s.u.N, dk ? dk.sx : 0, dk ? dk.sy : 0, dk ? dk.r * 0.29 : 0, dk ? dk.k : 0);
    }
    var me = {
      shape: function () { if (!Q) return; dots(); wires(); rounds(); flags(); }, marks: function () { if (Q) flags(); },
      hole: function (z, one, two) { data = [one, two].map(function (a) { var t = e.createTexture(); e.bindTexture(e.TEXTURE_2D, t); e.pixelStorei(e.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false); e.texImage2D(e.TEXTURE_2D, 0, e.RGBA, z, z, 0, e.RGBA, e.UNSIGNED_BYTE, a); [[e.TEXTURE_MIN_FILTER, e.LINEAR], [e.TEXTURE_MAG_FILTER, e.LINEAR], [e.TEXTURE_WRAP_S, e.CLAMP_TO_EDGE], [e.TEXTURE_WRAP_T, e.CLAMP_TO_EDGE]].forEach(function (p) { e.texParameteri(e.TEXTURE_2D, p[0], p[1]); }); return t; }); e.bindTexture(e.TEXTURE_2D, sky0); },
      draw: function (u, lens) {
        dk = DARK && data && DARK.k && DARK.r > 1 ? DARK : null;
        var k = 0, i; if (c.width !== cv.width || c.height !== cv.height) { c.width = cv.width; c.height = cv.height; } for (i in BACK) k++; if (k !== glide) { dots(); wires(); } else if (k) drift(); glide = k;
        e.viewport(0, 0, c.width, c.height); e.clearColor(0, 0, 0, 0); e.clear(e.COLOR_BUFFER_BIT);
        if (lines) { set(link, DIM * (1 - 0.25 * lens), lens); e.blendEquation(0x8008); e.blendFunc(e.ONE, e.ONE); fours(links, lines); }        // crossing links do not add up
        e.blendEquation(e.FUNC_ADD); e.blendFunc(e.ONE, e.ONE);
        if (many) { set(star, u, lens); e.uniform1f(star.u.E, N > 2000 ? Math.pow(2000 / N, 0.62) : 1); fours(stars, many, starLit); }
        if (groups.length) { set(path, u, lens); e.uniform2f(path.u.E, SC, SS); use(paths, 48, 3, 0, pathLit); e.bindBuffer(e.ELEMENT_ARRAY_BUFFER, steps); for (i = 0; i < groups.length; i++) { var q = groups[i].q; e.uniform4f(path.u.O, Q[q * 3], Q[q * 3 + 1], Q[q * 3 + 2], era); e.drawElements(e.TRIANGLES, groups[i].count, e.UNSIGNED_SHORT, groups[i].first); } }
        if (dk) {
          e.useProgram(dark.p); e.uniform4f(dark.u.S, W, H, dpr, 0); e.uniform4f(dark.u.F, W, H, dpr, Math.min(W, H) * 0.03); e.uniform4f(dark.u.O, dk.sx, dk.sy, dk.r, -0.24); e.uniform4f(dark.u.E, era * 1.5 % 6.283185, era * 3.1 % 6.283185, era * 5.7 % 6.283185, 1 + dk.heat); e.uniform1i(dark.u.I, 0); e.uniform1i(dark.u.J, 1);      // a small angle each: some phones count coarsely
          e.activeTexture(e.TEXTURE1); e.bindTexture(e.TEXTURE_2D, data[1]); e.activeTexture(e.TEXTURE0); e.bindTexture(e.TEXTURE_2D, data[0]); use(quad, 16, 1); e.blendFunc(e.ONE, e.ONE_MINUS_SRC_ALPHA); e.drawArrays(e.TRIANGLE_STRIP, 0, 4); e.bindTexture(e.TEXTURE_2D, sky0);
        }
      },
      end: function () { var x = e.getExtension('WEBGL_lose_context'); GL = null; if (x) x.loseContext(); if (c.parentNode) c.parentNode.removeChild(c); }
    };
    return me;
  }
  // ---- the black hole. It has a place of its own among the suns. Now and then it swallows a few planets that pass by,
  // and somewhere else its opposite, a white hole, throws them out again like shooting stars. Never while an agent is at work.
  var slowly = 1, hole = null, nextHole = 8, lastHole = -9, clock = 0, HOLE = null, WHITE = null, trace = null;
  // Its picture is worked out, not painted: for every point a ray of light is followed as gravity bends it, and what is kept is
  // which bit of the glowing disc that ray meets (first and second). That is why the far side of the disc shows above and
  // below the shadow. Done bit by bit while the galaxy already runs.
  function forge() {
    if (HOLE) return true; if (!trace) { var z0 = 320; trace = { z: z0, y: Math.round(z0 * 0.21), v: 0, a: new Uint8Array(z0 * z0 * 4), b: new Uint8Array(z0 * z0 * 4) }; for (var f0 = 0; f0 < z0 * z0; f0++) trace.a[f0 * 4] = trace.b[f0 * 4] = 242; }
    var t = trace, z = t.z, end = performance.now() + (step > 20 ? 6 : 2.5), CE = Math.cos(0.15), SE = Math.sin(0.15);
    while (t.y < z * 0.79 && performance.now() < end) {
      for (var i = 0; i < z / 2; i++) {                       // the left half; the right one is the same path mirrored
        var a = (i + 0.5 - z / 2) / (z / 2) * 10.4, b = -(t.y + 0.5 - z / 2) / (z / 2) * 10.4, px = a, py = b * CE + 40 * SE, pz = -40 * CE + b * SE, vx = 0, vy = -SE, vz = CE, hits = 0, out = 0;
        var hx = py * vz - pz * vy, hy = pz * vx - px * vz, hz = px * vy - py * vx, h2 = hx * hx + hy * hy + hz * hz, skip = 40 - Math.sqrt(Math.max(0, 225 - a * a - b * b)), n, r; px += vx * skip; py += vy * skip; pz += vz * skip;
        for (n = 0; n < 420 && hits < 2; n++) {
          r = Math.sqrt(px * px + py * py + pz * pz); if (r < 1 || (r > 15.2 && px * vx + py * vy + pz * vz > 0)) break;
          var s = Math.min(1.5, Math.max(0.045, (r - 0.9) * 0.13)), f = -1.5 * h2 / (r * r * r * r * r) * s, oy = py, ox = px, oz = pz; vx += px * f; vy += py * f; vz += pz * f; px += vx * s; py += vy * s; pz += vz * s;
          if (oy * py < 0) {                                  // through the plane of the disc
            var k = oy / (oy - py), dx = ox + (px - ox) * k, dz = oz + (pz - oz) * k, d = Math.sqrt(dx * dx + dz * dz), ok = d >= 2.6 && d <= 9.4; if (!ok && (hits || out)) continue; if (ok && out && !hits) out = 0;
            var to = hits ? t.b : t.a, q = Math.round((Math.min(9.6, Math.max(2.3, d)) - 2) / 8 * 255), l = (t.y * z + i) * 4, m = (t.y * z + z - 1 - i) * 4, c = dx / d * 127.5, g0 = Math.round(dz / d * 127.5 + 127.5);
            to[l] = to[m] = q; to[l + 1] = Math.round(127.5 + c); to[m + 1] = Math.round(127.5 - c); to[l + 2] = to[m + 2] = g0; to[l + 3] = to[m + 3] = ok ? 255 : 1; if (ok) hits++; else out = 1;
          }
        }
      }
      t.y++;
    }
    while (t.y >= z * 0.79 && t.v < z * 4 && performance.now() < end) { if (t.v % z && t.v % z < z - 1) verge(Math.floor(t.v / z) % 2 ? t.b : t.a, z, t.v % z, t.v < z * 2 ? 1 : 2); t.v++; }
    if (t.v >= z * 4) { if (GL) GL.hole(z, t.a, t.b); HOLE = t; trace = null; white(); }
    return !!HOLE;
  }
  // points that meet no disc take over their neighbour, just off the disc, or the picture gets a dotted line where the two are mixed
  function verge(d, z, y, pass) {
    for (var x = 1; x < z - 1; x++) for (var i = (y * z + x) * 4, n = 0; n < 4 && !d[i + 3]; n++) { var j = i + (n < 2 ? n * 8 - 4 : (n * 2 - 5) * z * 4), a = d[j + 3]; if (!a || (a > pass && a < 255)) continue; d[i] = d[j] < 128 ? 10 : 242; d[i + 1] = d[j + 1]; d[i + 2] = d[j + 2]; d[i + 3] = pass + 1; }
  }
  function still0() {                 // the same picture for the normal canvas, where the disc cannot turn
    if (HOLE.pic) return HOLE.pic; var z = HOLE.z, c = doc.createElement('canvas'), x, p, i, j; c.width = c.height = z; x = c.getContext('2d'); p = x.createImageData(z, z);
    for (i = 0; i < z * z; i++) {
      var R0 = 0, G0 = 0, B0 = 0, A0 = 0, X = (i % z + 0.5) / z * 2 - 1, Y = (Math.floor(i / z) + 0.5) / z * 2 - 1, dark = Math.sqrt(X * X + Y * Y) * 10.4 < 2.6;
      for (j = 0; j < 2; j++) {
        if (j && dark) { R0 += 5 * (1 - A0); G0 += 3 * (1 - A0); B0 += 13 * (1 - A0); A0 = 1; break; } var h = j ? HOLE.b : HOLE.a, k = i * 4; if (h[k + 3] < 255) continue;
        var d = h[k] / 255 * 8 + 2, o = Math.min(1, Math.max(0, (d - 2.6) / 6.8)), m = Math.min(1, o * 1.6), u = Math.max(0, o * 1.6 - 1) / 0.6, l = Math.min(1, Math.min(1, o * 12) * Math.pow(1 - o, 0.75) * (0.8 + 0.15 * Math.sin(d * 6.1 + Math.sin(d * 2.7) * 2) + 0.07 * Math.sin(d * 17)) * 1.65 * (1 + 0.34 * (h[k + 1] / 127.5 - 1))) * (1 - A0); R0 += l * 255; G0 += l * (250 - 70 * m - 86 * u); B0 += l * (228 - 126 * m + 14 * u); A0 += l;
      }
      if (A0 > 0) { p.data[i * 4] = R0 / A0; p.data[i * 4 + 1] = G0 / A0; p.data[i * 4 + 2] = B0 / A0; p.data[i * 4 + 3] = A0 * 255; }
    }
    x.putImageData(p, 0, 0); [[5, 0.16], [2.6, 0.4], [1.2, 0.95]].forEach(function (w) { x.strokeStyle = 'rgba(255,236,200,' + w[1] + ')'; x.lineWidth = w[0]; x.beginPath(); x.arc(z / 2, z / 2, 2.62 / 10.4 * z / 2, 0, 6.2832); x.stroke(); }); return HOLE.pic = c;
  }
  function white() {                  // the arms of the white hole, seen from above; they are tilted and turned when drawn
    if (WHITE) return WHITE; var z = 200, c = canvas(z), x = c.getContext('2d'), m = z / 2, i, j, t, q; x.translate(m, m); x.globalCompositeOperation = 'lighter';
    for (i = 0; i < 5; i++) for (j = 0; j < 3; j++) {         // each arm: a broad violet one, a blue one in it, and a white edge
      var w = [0.2, 0.12, 0.035][j], lead = [0, 0.05, 0.13][j], up = [], down = []; for (t = 0; t <= 1.001; t += 0.04) { var a = i * 1.25664 + t * 2.75, r = m * (0.1 + 0.86 * t), k = w * Math.sin(Math.min(1, t * 1.02 + 0.12) * 3.1416) * (1 - 0.3 * t); up.push([Math.cos(a + lead + k) * r, Math.sin(a + lead + k) * r]); down.unshift([Math.cos(a + lead - k) * r, Math.sin(a + lead - k) * r]); }
      q = x.createRadialGradient(0, 0, 0, 0, 0, m); q.addColorStop(0, ['rgba(180,150,255,.75)', 'rgba(130,225,255,.85)', '#fff'][j]); q.addColorStop(0.55, ['rgba(160,120,255,.5)', 'rgba(120,205,255,.6)', 'rgba(255,255,255,.95)'][j]); q.addColorStop(1, ['rgba(200,120,255,0)', 'rgba(130,190,255,0)', 'rgba(210,240,255,0)'][j]);
      x.fillStyle = q; x.beginPath(); up.concat(down).forEach(function (p, n) { x[n ? 'lineTo' : 'moveTo'](p[0], p[1]); }); x.closePath(); x.fill();
    }
    return WHITE = c;
  }
  function unflat(x, y, k) {          // from the screen back into the galaxy, as deep as k
    var v = view, a = (x - W / 2) / (v.unit * k), b = (v.my - y) / (v.unit * k), d = (v.eye - 3.1 / k) * R, z1 = d * v.cp - b * v.sp;
    return [a * v.cy - z1 * v.sy + cam[0], b * v.cp + d * v.sp + cam[1], a * v.sy + z1 * v.cy + cam[2]];
  }
  function prey(u) {                  // the planets nearest to it in the picture, and a free place far away to give them back
    var h = DARK, out = null, i, l = ORDER.filter(function (b) { var j = b.i * 3, k = S[j + 2]; return !b.sun && b.home && k > 0.4 && k < 9 && b.i !== goal && era - b.home.born > 6 && S[j] > 0 && S[j] < W && S[j + 1] > 0 && S[j + 1] < H * 0.95; })
      .map(function (b) { var a = S[b.i * 3] - h.sx, c = S[b.i * 3 + 1] - h.sy; return [Math.sqrt(a * a + c * c), b]; }).filter(function (e) { return e[0] < W * 0.5 && e[0] > h.r * 0.7; }).sort(function (a, b) { return a[0] - b[0]; }).slice(0, 3);
    if (!l.length) return null;
    for (i = 0; i < 60; i++) {
      var x = W * (0.14 + Math.random() * 0.72), y = H * (0.18 + Math.random() * 0.46), d = Math.abs(x - h.sx) + Math.abs(y - h.sy) * 0.8, room = 1e9;
      ORDER.forEach(function (b) { if (b.sun && S[b.i * 3 + 2]) { var a = S[b.i * 3] - x, c = S[b.i * 3 + 1] - y; room = Math.min(room, Math.sqrt(a * a + c * c) - (b.at || 0)); } }); d += Math.min(room, 80 * u) * 2; if (!out || d > out[2]) out = [x, y, d];
    }
    var to = unflat(out[0], out[1], Math.min(4, Math.max(0.7, h.k))); if (leg() === 'hole') to = [to[0] - h.x, to[1] - h.y, to[2] - h.z, 1];      // the camera flies along with the black hole: so does its way out
    return { t: 0, to: to, side: h.sx > W / 2 ? 1 : -1, eat: l.map(function (e) { return e[1]; }) };
  }
  function swallow(dt, u, lens) {     // where it is on the screen, and the planets that are being eaten or given back
    var h = DARK, w = leg(); clock += dt / 1000 * (mode === 'agent' ? 1 : pace); if (!ORBITS || !h || !forge()) { if (hole) spare(); return; }
    flat(h.x, h.y, h.z); h.sx = flatX; h.sy = flatY; h.k = flatK > 14 ? 0 : flatK; h.r = 46 * u * (h.k > 1 ? Math.pow(h.k, 0.8) : h.k); h.heat = h.heat || 0; var hot = 0;
    if (!hole) {
      h.heat += (0 - h.heat) * Math.min(1, dt / 500);
      if (!h.k || h.sx < W * 0.08 || h.sx > W * 0.92 || h.sy < H * 0.08 || h.sy > H * 0.9 || clock < (w === 'hole' || w === 'whole' ? lastHole + 7 : nextHole) || mode === 'agent' || mode === 'look' || pulses.length || lens > 0.1 || w === 'fly' || Math.abs(vel[0]) + Math.abs(vel[1]) + Math.abs(vel[2]) > R * 0.05 || Math.abs(vel[3]) > 0.06) return;     // only once the camera rests
      hole = prey(u); if (!hole) { nextHole = clock + 1; return; } lastHole = clock; nextHole = clock + 13.5 + Math.random() * 3; hole.eat.forEach(function (b, i) { b.gulp = { d: i }; b.mag = 1; }); return;
    }
    var T = hole.t += dt / 1000 * (mode === 'agent' ? 3 : pace), changed = false, e = hole, c = e.to[3] || 0; flat(e.to[0] + c * h.x, e.to[1] + c * h.y, e.to[2] + c * h.z); e.x = flatX; e.y = flatY; e.s = flatK;
    e.eat = e.eat.filter(function (b) {
      var o = b.gulp, j = b.i * 3, x = S[j], y = S[j + 1], a = (T - 0.2 - o.d * 0.5) / 2.1, z = (T - 3.7 - o.d * 0.36) / 1.3; if (a <= 0) return true; if (!o.on) { o.on = changed = true; }
      if (a < 1) {                    // round and in, faster and faster, drawn long; the last bit along its glowing disc
        var dx = x - h.sx, dy = y - h.sy, p = Math.atan2(dy, dx) - e.side * 6.6 * Math.pow(a, 2.3), r = Math.sqrt(dx * dx + dy * dy) * (1 - Math.pow(a, 1.7)), sq = 1 - 0.72 * Math.pow(a, 1.6), X = Math.cos(p) * r, Y = Math.sin(p) * r * sq; S[j] = h.sx + X * 0.971 + Y * 0.238; S[j + 1] = h.sy - X * 0.238 * a + Y * 0.971;
        b.mag = 1 - 0.88 * Math.pow(a, 2.6); b.long = 1 + 1.9 * a * a; b.pull = Math.atan2(S[j + 1] - h.sy, S[j] - h.sx) + 1.57 * a; if (a > 0.72) hot = Math.max(hot, 1 - Math.abs(a - 0.95) * 4); return true;
      }
      if (z < 0) { b.mag = 0; S[j + 2] = 0; return true; }
      if (z < 1) { o.q = z; var q = 1 - Math.pow(1 - z, 2.3), m = Math.sin(z * 3.14) * 0.16 * e.side; S[j] = e.x + (x - e.x) * q - (y - e.y) * m; S[j + 1] = e.y + (y - e.y) * q + (x - e.x) * m; b.mag = 0.2 + 0.8 * q; b.long = 1 + (1 - q) * 0.9; b.pull = Math.atan2(y - e.y, x - e.x); return true; }
      free0(b); changed = true; return false;
    });
    h.heat += (Math.max(0, hot) * 0.75 - h.heat) * Math.min(1, dt / 140); if (changed && GL) GL.marks(); if (T > 6.3 && !e.eat.length) hole = null;
  }
  function free0(b) { delete b.gulp; delete b.mag; delete b.long; }
  function spare() { if (hole) hole.eat.forEach(free0); hole = null; if (GL) GL.marks(); }
  function streak(x0, y0, x1, y1, w, c, al) { var k = g.createLinearGradient(x1, y1, x0, y0); k.addColorStop(0, '#fff'); k.addColorStop(0.18, c); k.addColorStop(1, rgba(c, 0)); g.globalAlpha = al; g.strokeStyle = k; g.lineCap = 'round'; g.lineWidth = w; g.beginPath(); g.moveTo(x0, y0); g.lineTo(x1, y1); g.stroke(); g.fillStyle = '#fff'; star(g, x1, y1, w * 4, w); }
  function puff(t, a, b) { t = (t - a) / (b - a); return t < 0 ? 0 : t > 1 ? 1 : t; }
  function abyss() {                  // under the planets, where there is no graphics chip to draw it
    var h = DARK; if (GL || !h || !h.k || !HOLE || h.sx < -h.r || h.sx > W + h.r || h.sy < -h.r || h.sy > H + h.r) return;
    g.save(); g.translate(h.sx, h.sy); g.rotate(-0.24); g.globalCompositeOperation = 'lighter'; g.globalAlpha = 0.4 + 0.3 * h.heat; g.drawImage(sprite('#ff9a4d', 1), -h.r * 1.5, -h.r * 0.62, h.r * 3, h.r * 1.24); g.globalCompositeOperation = 'source-over'; g.globalAlpha = 1; g.drawImage(still0(), -h.r, -h.r, h.r * 2, h.r * 2); g.restore();
  }
  function holes(u) {                 // over them: the white hole and what it throws out
    var h = hole; if (!h || h.x === undefined || !h.s) return; var T = h.t, s = (h.s > 1 ? Math.pow(h.s, 0.8) : h.s) * u, a = puff(T, 2.9, 3.7), q = puff(T, 5.5, 6.2), r;
    g.globalCompositeOperation = 'lighter';
    if (a > 0 && q < 1) {
      r = Math.max(0.5, Math.min(46 * s, Math.min(W, H) * 0.27) * (1 + 2.2 * Math.pow(a - 1, 3) + 1.2 * Math.pow(a - 1, 2)) * (1 - q * q)); g.save(); g.translate(h.x, h.y); g.rotate(-0.18 * h.side);
      g.globalAlpha = 0.6; g.drawImage(sprite('#8fc8ff', 1), -r * 1.7, -r, r * 3.4, r * 2); g.save(); g.scale(1, 0.5); g.rotate(T * 2.6 * h.side); if (h.side < 0) g.scale(1, -1); g.globalAlpha = 0.95; g.drawImage(white(), -r, -r, r * 2, r * 2); g.rotate(0.6); g.globalAlpha = 0.5; g.drawImage(white(), -r * 0.62, -r * 0.62, r * 1.24, r * 1.24); g.restore();
      var c = r * (0.19 + 0.015 * Math.sin(T * 23)), k = g.createRadialGradient(0, 0, 0, 0, 0, c * 1.5); k.addColorStop(0, '#fff'); k.addColorStop(0.5, '#fff'); k.addColorStop(0.68, 'rgba(190,236,255,.75)'); k.addColorStop(1, 'rgba(140,200,255,0)'); g.globalAlpha = 1; g.fillStyle = k; g.beginPath(); g.arc(0, 0, c * 1.5, 0, 6.2832); g.fill(); g.fillStyle = '#fff'; g.globalAlpha = 0.9; star(g, 0, 0, r * 0.95, r * 0.028); g.restore();
    }
    [2.95, 6.1].forEach(function (f) { var t = (T - f) / 0.45; if (t > 0 && t < 1) { g.globalAlpha = 1 - t; g.fillStyle = '#d6f1ff'; star(g, h.x, h.y, (14 + 54 * Math.sin(t * 1.57)) * s, 3 * s * (1 - t)); } });     // a flash when it opens and when it shuts
    h.eat.forEach(function (b) { var o = b.gulp, j = b.i * 3; if (!o || !(o.q > 0) || o.q >= 1) return; var x = S[j], y = S[j + 1], l = 1 - o.q, c = PAL[G[b.i] % PAL.length]; streak(x + (h.x - x) * Math.min(1, 0.55 * l + 0.2), y + (h.y - y) * Math.min(1, 0.55 * l + 0.2), x, y, 3.4 * u * (0.4 + l), c === '#ffffff' ? '#aee4ff' : c, Math.min(1, l * 2.4)); });
    g.globalAlpha = 1; g.lineCap = 'butt';
  }
  function shapes() { if (GL) GL.shape(); }
  // Small rings are drawn once for each size and used again: a ring is six strokes, and there can be many.
  var RINGS = {};
  function bands(x, r, back, front) {
    x.lineCap = 'butt';
    for (var n = 0; n < 3; n++) {
      var q = n === 1 ? 1.86 : n ? 2.2 : 1.55; x.globalAlpha = n === 1 ? 0.6 : n ? 0.4 : 0.85; x.strokeStyle = n === 1 ? '#fff0b8' : '#ff9ecb'; x.lineWidth = Math.max(0.7, r * (n === 1 ? 0.3 : n ? 0.16 : 0.2));
      if (back) { x.beginPath(); x.ellipse(0, 0, r * q, r * q * 0.3, 0, Math.PI, 6.2832); x.stroke(); } if (front) { x.beginPath(); x.ellipse(0, 0, r * q, r * q * 0.3, 0, 0, Math.PI); x.stroke(); }
    }
  }
  function ring(x, y, r, tilt, front) {
    lay(x, y, Math.cos(tilt), Math.sin(tilt)); if (r > 14) { bands(g, r, !front, front); flatly(); return; }
    var n = r < 5 ? Math.round(r * 4) : 20 + Math.round(Math.log(r / 5) * 20), key = n + '/' + dpr, p = RINGS[key];
    if (!p) {
      var r0 = n < 1 ? 0.25 : n < 20 ? n / 4 : 5 * Math.exp((n - 20) / 20), k = dpr * 2, w = Math.ceil((r0 * 2.3 + 1) * k), h = Math.ceil((r0 * 0.76 + 1) * k), c = canvas(1), q; c.width = w * 2; c.height = h * 2; q = c.getContext('2d'); q.setTransform(k, 0, 0, k, w, h); bands(q, r0, 1, 1); p = RINGS[key] = { c: c, w: w, h: h, k: k * r0 };
    }
    var s = r / p.k; g.globalAlpha = 1; g.drawImage(p.c, 0, front ? p.h : 0, p.w * 2, p.h, -p.w * s, front ? 0 : -p.h * s, p.w * 2 * s, p.h * s); flatly();
  }
  function lay(x, y, c, s) { g.setTransform(dpr * c, dpr * s, -dpr * s, dpr * c, dpr * x, dpr * y); }       // the pen at x, y, turned
  function flatly() { g.setTransform(dpr, 0, 0, dpr, 0, 0); }
  function shine(n, x, y, turn, c, al) { lay(x, y, Math.cos(turn), Math.sin(turn)); g.globalAlpha = al; g.drawImage(corona(n), -c, -c, c * 2, c * 2); }
  function deeper(a, b) { return S[a.i * 3 + 2] - S[b.i * 3 + 2]; }
  var flare = null, lastBorn = -1e9, FLARES = [[0.45, 9, '#ffb0dc'], [0.8, 20, '#8fd8ff'], [1.25, 12, '#ffe08a'], [1.6, 30, '#c9a0ff'], [1.9, 14, '#8fffe0']];
  function sky(now, u, lens) {
    flare = null; trails(u, lens); abyss(); ORDER.sort(deeper);
    for (var o = 0; o < ORDER.length; o++) {
      var b = ORDER[o], k = S[b.i * 3 + 2], x = S[b.i * 3], y = S[b.i * 3 + 1]; if (!k || k > 30) continue;
      var r = b.r * u * (k > 1 ? Math.pow(k, 0.8) : k) * (b.mag === undefined ? 1 : b.mag), m = r * 5; if (r < 0.2) continue; if (x < -m || y < -m || x > W + m || y > H + m) continue;
      var fade = lit && !lit[b.i] ? 1 - 0.4 * lens : 1;
      b.at = r;
      if (b.sun) {
        for (var hot = 0, n = 0; n < pulses.length; n++) if (pulses[n].i === b.i && now > pulses[n].t) hot = Math.max(hot, 1 - (now - pulses[n].t) / LIFE);   // it flares when an agent opens it
        var c = r * (3.1 + 0.18 * Math.sin(now / 1700 + b.seed) + hot * 1.3);
        g.globalCompositeOperation = 'lighter'; g.globalAlpha = 0.8 * fade; g.drawImage(corona(0), x - c, y - c, c * 2, c * 2);
        if (b.giant) { shine(1, x, y, now / 41000, c * 1.42, 0.62 * fade); shine(2, x, y, now / 41000 - now / 52000, c * 1.22, 0.5 * fade); }
        if (r > 5) { shine(1, x, y, now / 23000 + b.seed, c * 0.95, 0.75 * fade); shine(2, x, y, now / -31000 + b.seed, c * 0.95, 0.75 * fade); }
        flatly(); g.globalCompositeOperation = 'source-over'; if (b.ring) ring(x, y, r, b.tilt, 0);
        g.globalAlpha = 1; g.drawImage(sun(), x - r, y - r, r * 2, r * 2); if (r > 9 && (!flare || r > flare.r) && x > 0 && x < W && y > 0 && y < H) flare = { x: x, y: y, r: r };
      } else {
        g.globalCompositeOperation = 'source-over'; if (b.ring) ring(x, y, r, b.tilt, 0);
        var z = r * 112 / 88, dx = b.lit === undefined ? 1 : S[b.lit * 3] - x, dy = b.lit === undefined ? 0 : S[b.lit * 3 + 1] - y, l = Math.sqrt(dx * dx + dy * dy); if (!l) { dx = l = 1; dy = 0; }       // its bright side faces its sun
        if (b.long) { flatly(); g.translate(x, y); g.rotate(b.pull); g.scale(b.long, 1 / Math.sqrt(b.long)); g.rotate(Math.atan2(dy, dx) - b.pull); } else lay(x, y, dx / l, dy / l);
        g.globalAlpha = 0.55 + 0.45 * fade; g.drawImage(b.pic, -z, -z, z * 2, z * 2); flatly();
        if (b.moon && r > 4 && !b.gulp) {
          var mt = now / (2600 + b.h * 12) + b.h, mx = x + Math.cos(mt) * r * 1.75, my = y + Math.sin(mt) * r * 0.55, mr = r * 0.24, back = Math.sin(mt) < 0;
          if (!back || Math.abs(mx - x) > r * 0.9) { g.globalAlpha = 1; g.fillStyle = '#1b1145'; g.beginPath(); g.arc(mx, my, mr * 1.3, 0, 6.2832); g.fill(); g.fillStyle = b.h & 1 ? '#ffe9b8' : '#cfe0ff'; g.beginPath(); g.arc(mx, my, mr, 0, 6.2832); g.fill(); }
        }
      }
      if (b.ring) ring(x, y, r, b.tilt, 1);
    }
    g.globalCompositeOperation = 'lighter'; g.globalAlpha = 1;
    if (flare) for (o = 0; o < 5; o++) {
      var q = FLARES[o], fx = flare.x + (W / 2 - flare.x) * q[0], fy = flare.y + (H / 2 - flare.y) * q[0], far = Math.min(1, (Math.abs(flare.x - W / 2) + Math.abs(flare.y - H / 2)) / 90);
      g.globalAlpha = 0.17 * far; g.fillStyle = q[2]; g.beginPath(); for (n = 0; n < 6; n++) g.lineTo(fx + Math.cos(n * 1.0472 + 0.3) * q[1] * u, fy + Math.sin(n * 1.0472 + 0.3) * q[1] * u); g.fill();
    }
    g.globalAlpha = 1;
  }
  // speed lines while the camera dashes to a note, twinkling stars, and a shooting star now and then
  function mood(now, u) {
    var v = Math.sqrt(vel[0] * vel[0] + vel[1] * vel[1] + vel[2] * vel[2]) / R + Math.abs(vel[3]) * 0.35, n, a, q = mode === 'agent' ? Math.min(1, (v - 0.35) * 1.3) : 0, far = Math.sqrt(W * W + H * H) / 2;
    if (q > 0) {
      g.globalAlpha = 0.55 * q; g.fillStyle = '#fff'; g.beginPath();
      for (n = 0; n < 34; n++) { a = Math.random() * 6.2832; var l = far * (0.56 + Math.random() * 0.3), w = 0.004 + Math.random() * 0.011; g.moveTo(W / 2 + Math.cos(a) * l, H / 2 + Math.sin(a) * l); g.lineTo(W / 2 + Math.cos(a - w) * far * 1.1, H / 2 + Math.sin(a - w) * far * 1.1); g.lineTo(W / 2 + Math.cos(a + w) * far * 1.1, H / 2 + Math.sin(a + w) * far * 1.1); }
      g.fill();
    }
    g.fillStyle = '#fff';
    for (n = 0; n < 12; n++) { a = Math.sin(now / (900 + n * 130) + n * 2.1); if (a > 0.2) { g.globalAlpha = (a - 0.2) * 0.8; star(g, (n * 0.618 + 0.07) % 1 * W, (n * 0.377 + 0.05) % 0.62 * H, (3 + n % 4 * 1.7) * a * u, 0.9 * u); } }
    a = now % 11000; if (a < 900) { n = Math.floor(now / 11000) * 0.37 % 1; q = a / 900; var x = W * (0.25 + n * 0.7) - q * W * 0.3, y = H * 0.06 + n * H * 0.12 + q * H * 0.26, k = g.createLinearGradient(x, y, x + W * 0.13, y - H * 0.113); k.addColorStop(0, '#fff'); k.addColorStop(1, 'rgba(255,170,220,0)'); g.strokeStyle = k; g.lineWidth = 2.2 * u; g.globalAlpha = Math.sin(q * 3.14); g.beginPath(); g.moveTo(x, y); g.lineTo(x + W * 0.13, y - H * 0.113); g.stroke(); star(g, x, y, 8 * u, 2 * u); }
    g.globalAlpha = 1;
  }
  function sharp() { dpr = Math.min(devicePixelRatio || 1, quality > 2 ? 1 : quality > 1 ? 1.4 : 2); cv.width = W * dpr; cv.height = H * dpr; g.imageSmoothingQuality = 'high'; }
  function size() {
    W = innerWidth; H = innerHeight; cardW = 0; sharp(); BD = Math.min(devicePixelRatio || 1, 2); bg.width = W * BD; bg.height = H * BD;
    var f = Math.min(W, H) * 0.03;
    edges = [edge(0, 0, 0, f, 0, 0, W, f), edge(0, H, 0, H - f, 0, H - f, W, f), edge(0, 0, f, 0, 0, 0, f, H), edge(W, 0, W - f, 0, W - f, 0, f, H)];
    fit();
    // the painted sky is drawn once: twilight, a milky way, stars and cel clouds with a lit rim
    var x = bg.getContext('2d'), rnd = dice(23), q, i, n, m; x.setTransform(BD, 0, 0, BD, 0, 0); x.clearRect(0, 0, W, H); q = x.createLinearGradient(0, 0, 0, H);
    [[0, '#09092f'], [0.15, '#0e0d3f'], [0.3, '#15114f'], [0.44, '#1f1560'], [0.56, '#301b70'], [0.67, '#48217f'], [0.77, '#66298a'], [0.86, '#8b3390'], [0.93, '#b04392'], [1, '#d45a90']].forEach(function (c) { q.addColorStop(c[0], c[1]); }); x.fillStyle = q; x.fillRect(0, 0, W, H);
    x.save(); x.translate(W * 0.6, H * 1.02); x.scale(1, Math.min(0.5, H / W)); q = x.createRadialGradient(0, 0, 0, 0, 0, W * 0.7); q.addColorStop(0, 'rgba(255,120,96,.42)'); q.addColorStop(0.4, 'rgba(255,76,140,.18)'); q.addColorStop(1, 'rgba(170,40,210,0)'); x.fillStyle = q; x.beginPath(); x.arc(0, 0, W * 0.7, 0, 6.2832); x.fill(); x.restore();
    x.save(); x.translate(W * 0.5, H * 0.36); x.rotate(-0.42); for (i = 0; i < 70; i++) { var bx = (rnd() - 0.5) * W * 1.4, by = (rnd() + rnd() - 1) * H * 0.2, br = H * (0.06 + rnd() * 0.16); q = x.createRadialGradient(bx, by, 0, bx, by, br); n = rnd(); q.addColorStop(0, n < 0.4 ? 'rgba(110,130,255,.10)' : n < 0.75 ? 'rgba(200,110,240,.09)' : 'rgba(110,230,255,.07)'); q.addColorStop(1, 'rgba(120,100,255,0)'); x.fillStyle = q; x.fillRect(bx - br, by - br, br * 2, br * 2); }
    for (i = 0; i < 260; i++) { x.fillStyle = 'rgba(255,255,255,' + (0.15 + rnd() * 0.5) + ')'; x.fillRect((rnd() - 0.5) * W * 1.4, (rnd() + rnd() + rnd() - 1.5) * H * 0.3, 1, 1); } x.restore();
    for (i = 0; i < 170; i++) { x.fillStyle = 'rgba(255,240,255,' + (0.15 + rnd() * 0.55) + ')'; n = rnd() < 0.12 ? 2 : 1; x.fillRect(rnd() * W, rnd() * H * 0.85, n, n); }
    [['#7b3799', '#d873b4', 0.20, '#561f82'], ['#562a8c', '#ff9cc4', 0.13, '#371873'], ['#331970', '#cf80ea', 0.065, '#190d4a']].forEach(function (c) {   // far, middle, near
      var puffs = []; for (n = -0.04; n < 1.06; n += 0.05 + rnd() * 0.05) {     // heaps: wide at the foot, narrower towards the top
        var tall = H * c[2] * (0.3 + Math.pow(rnd(), 1.7) * 1.05), size = H * (0.045 + rnd() * 0.03), up = 0, t;
        while (up < tall) { t = up / tall; for (m = -1; m < 2; m++) puffs.push([W * n + m * size * (1.25 - t * 0.95) + (rnd() - 0.5) * size * 0.5, H - up - (m ? 0 : size * 0.35), size * (1.05 - t * 0.3) * (0.85 + rnd() * 0.3)]); up += size * 0.75; }
      }
      var cg = x.createLinearGradient(0, H * (1 - c[2] * 1.3), 0, H); cg.addColorStop(0, c[0]); cg.addColorStop(1, c[3]);
      [[c[1], 0], [cg, 2.2]].forEach(function (k) { x.fillStyle = k[0]; x.beginPath(); puffs.forEach(function (p) { x.moveTo(p[0] + p[2], p[1] + k[1]); x.arc(p[0], p[1] + k[1], p[2], 0, 6.2832); }); x.fill(); x.fillRect(0, H * (1 - c[2] * 0.12) + k[1], W, H); });
    });
    q = x.createLinearGradient(0, H, 0, H * 0.94); q.addColorStop(0, 'rgba(6,7,16,.9)'); q.addColorStop(1, 'rgba(6,7,16,0)'); x.fillStyle = q; x.fillRect(0, 0, W, H);
  }
  function edge(x0, y0, x1, y1, x, y, w, h) { var q = g.createLinearGradient(x0, y0, x1, y1); q.addColorStop(0, 'rgba(0,0,0,1)'); q.addColorStop(1, 'rgba(0,0,0,0)'); return [q, x, y, w, h]; }
  // the size and height at which the whole galaxy fits the screen, whichever way it is turned
  function fit() {
    if (!N) return;
    var xs = [], ys = [], sp = Math.sin(TILT), cp = Math.cos(TILT), step = Math.max(1, Math.floor(N / 600)), i, a;
    for (a = 0; a < 6; a++) for (i = 0; i < N; i += step) {
      var t = a * 1.0472, x = P[i * 3], y = P[i * 3 + 1], z = P[i * 3 + 2], z1 = z * Math.cos(t) - x * Math.sin(t), k = 3.1 / Math.max(3.1 - (z1 * cp + y * sp) / R, 0.25);
      xs.push(Math.abs(x * Math.cos(t) + z * Math.sin(t)) * k); ys.push((z1 * sp - y * cp) * k);
    }
    var num = function (a, b) { return a - b; }; xs.sort(num); ys.sort(num);
    var top = ys[Math.floor(ys.length * 0.005)], low = ys[Math.floor(ys.length * 0.995)], wide = xs[Math.floor(xs.length * 0.995)];
    FIT = Math.min(W * 0.47 / (wide || 1), H * 0.9 / ((low - top) || 1)); MID = (top + low) / 2 * FIT;
  }
  function graph(d) {
    if (!d || !d.p || d.v === ver) return;
    try {
      var p = new Int16Array(bytes(d.p).buffer), l = new Uint16Array(bytes(d.l).buffer), i;
      N = d.n; K = d.h ? bytes(d.h) : null; G = bytes(d.g); L = l; var oldQ = Q, oldHome = HOME, oldKeys = KEYS, oldNew = NEW, was = {}, to = function (n) { var j = was[oldKeys[n]]; return j === undefined ? -1 : j; }; P = new Float32Array(N * 3); D = new Uint16Array(N); S = new Float32Array(N * 3);
      var cx = 0, cy = 0, cz = 0, r = [];
      for (i = 0; i < N; i++) { cx += p[i * 3]; cy += p[i * 3 + 1]; cz += p[i * 3 + 2]; }
      cx /= N || 1; cy /= N || 1; cz /= N || 1;
      for (i = 0; i < N; i++) { var a = P[i * 3] = p[i * 3] - cx, b = P[i * 3 + 1] = p[i * 3 + 1] - cy, c = P[i * 3 + 2] = p[i * 3 + 2] - cz; r.push(Math.sqrt(a * a + b * b + c * c)); }
      KEYS = []; for (i = 0; i < N; i++) { KEYS.push(p[i * 3] + ',' + p[i * 3 + 1] + ',' + p[i * 3 + 2]); was[KEYS[i]] = i; }     // the same note after a change: it sits in the same place
      r.sort(function (a, b) { return a - b; }); R = r[Math.floor(N * 0.97)] || 1;   // a few far notes do not shrink the rest
      for (i = 0; i < l.length; i++) D[l[i]]++;
      if (ver) { pulses = []; lastOf = {}; }
      visits = []; been = []; goal = -1; mode = ''; lit = LIT = null; stop = null;
      fit(); Q = new Float32Array(P); HOME = {}; BACK = {}; NEW = {};
      if (ver && ORBITS && oldQ) oldKeys.forEach(function (_, n) {      // planets stay on their paths when a note is added
        var j = to(n); if (j < 0) return; if (oldNew[n]) NEW[j] = 1; if (!oldHome[n]) return;
        Q[j * 3] = oldQ[n * 3]; Q[j * 3 + 1] = oldQ[n * 3 + 1]; Q[j * 3 + 2] = oldQ[n * 3 + 2]; HOME[j] = oldHome[n]; if (HOME[j].q !== undefined) HOME[j].q = to(HOME[j].q);
      });
      if (hole) spare(); ver = d.v; fresh(); msg.style.display = 'none';
    } catch (e) { msg.textContent = 'The graph could not be read'; }
  }
  // the other ends of a note's links
  function ends(i) {
    var all = [], m;
    for (m = 0; m < L.length; m += 2) { if (L[m] === i) all.push(L[m + 1]); else if (L[m + 1] === i) all.push(L[m]); }
    return all;
  }
  // what does not change from frame to frame: each note's picture and size, grouped by picture so the phone can draw them in one go
  var SPR = [], SIZE = null, PLAIN = null, LIT = null, btnEl = document.getElementById('btn');
  function prepare() {
    var by = {}, i, c, n = 0; SIZE = new Float32Array(N); PLAIN = new Uint16Array(N); SPR = [];
    for (i = 0; i < N; i++) { SIZE[i] = 3.4 + Math.min(Math.sqrt(D[i]), 9) * 1.5; if (BODY && BODY[i]) continue; c = G[i] % PAL.length; (by[c] = by[c] || []).push(i); }
    for (c in by) { SPR.push({ pic: twinkle(PAL[c]), c: +c, from: n, to: n + by[c].length }); PLAIN.set(by[c], n); n += by[c].length; }
  }
  function fresh() { if (tour && tour.v === ver) (tour.n || []).forEach(function (i) { NEW[i] = 1; }); bodies(); }
  function onPulse(d) {
    if (!d || !d.e || !d.e.length) return;
    var fresh = d.e.filter(function (e) { return e[0] > lastSeq; });
    if (first) fresh = fresh.slice(-4);
    first = false; if (!fresh.length) return;
    lastSeq = d.e[d.e.length - 1][0];
    var now = performance.now();
    fresh.forEach(function (e, i) {
      var at = now + Math.min(i * 260, 2000), prev = lastOf[e[1]], a = agent(e[1]);
      if (e[3] >= 0 && e[3] < N && d.v === ver) {
        pulses.push({ i: e[3], to: ends(e[3]), from: prev !== undefined && prev !== e[3] ? prev : -1, c: a[1], op: e[2], t: at });
        lastOf[e[1]] = e[3]; visits.push({ i: e[3], t: at }); if (e[2] !== 'r' && !NEW[e[3]]) { NEW[e[3]] = 1; bodies(); }
      }
      setTimeout(function () { caption(a, e[2], e[4]); }, at - now);
    });
    pulses = pulses.slice(-24); wake();
  }
  function caption(a, op, name) {
    var key = a[0] + op + name, last = cap.lastChild, el;
    if (last && last.k === key) { clearTimeout(last.t); last.style.opacity = 1; el = last; }   // the same note again: keep one line
    else {
      el = document.createElement('div'); el.className = 'c'; el.k = key;
      ['i', 'b', 'span', 'em'].forEach(function (t) { el.appendChild(document.createElement(t)); });
      el.children[0].style.background = a[1]; el.children[1].textContent = a[0]; el.children[1].style.color = a[1];
      el.children[2].textContent = OPS[op] || op; el.children[3].textContent = name; cap.appendChild(el);
      while (cap.children.length > 3) { clearTimeout(cap.firstChild.t); cap.removeChild(cap.firstChild); }
    }
    el.t = setTimeout(function () { el.style.opacity = 0; el.t = setTimeout(function () { if (el.parentNode) cap.removeChild(el); }, 700); }, LIFE);
  }

  var raised = -1e9, calmSince = 0, patience = 30000;
  var lastT = 0, slow = 0, busyRun = false, timer = 0, raf = 0;
  function draw(now) {
    raf = 0;
    var gapT = now - lastT, dt = Math.min(gapT, 100), t0 = performance.now(); lastT = now;
    if (now - touched > 2500) yaw += dt * (0.00006 + 0.00007 * cam[5]) * (slowly += ((hole ? 0.22 : 1) - slowly) * Math.min(1, dt / 700));
    if (now - touched > 30000) { zoom += (1 - zoom) * dt * 0.0015; pitch += (TILT - pitch) * dt * 0.0015; }
    var sy = Math.sin(yaw), cyw = Math.cos(yaw), sp = Math.sin(pitch - cam[6]), cp = Math.cos(pitch - cam[6]);
    var from = target(); travel(dt); var to0 = target(); if (from) { cam[0] += to0[0] - from[0]; cam[1] += to0[1] - from[1]; cam[2] += to0[2] - from[2]; }     // the camera flies along with what it looks at
    camera(now, dt);
    view = { sy: sy, cy: cyw, sp: sp, cp: cp, eye: cam[3], unit: FIT * zoom, my: H / 2 - MID * zoom * cam[4] };
    var eye = cam[3], unit = FIT * zoom, my0 = H / 2 - MID * zoom * cam[4], lens = Math.max(0, Math.min(1, cam[5])), i, j;
    // where everything is on the screen. The graphics chip places the stars itself: without lit links or an agent only suns and planets matter here
    var few = GL && BODY && lens < 0.01 && !pulses.length, many = few ? ORDER.length : N;
    for (var o = 0; o < many; o++) {
      i = few ? ORDER[o].i : o; var x = Q[i * 3] - cam[0], y = Q[i * 3 + 1] - cam[1], z = Q[i * 3 + 2] - cam[2], x1 = x * cyw + z * sy, z1 = z * cyw - x * sy, y1 = y * cp - z1 * sp, z2 = z1 * cp + y * sp;
      var deep = eye - z2 / R, k = 3.1 / Math.max(deep, 0.05);
      S[i * 3] = W / 2 + x1 * unit * k; S[i * 3 + 1] = my0 - y1 * unit * k; S[i * 3 + 2] = deep < 0.08 ? 0 : k;   // 0: behind the camera
    }
    var u = Math.max(0.75, Math.min(W, H) / 420) * Math.sqrt(zoom); swallow(dt, u, lens);
    g.setTransform(dpr, 0, 0, dpr, 0, 0); g.clearRect(0, 0, W, H);
    if (!GL && L && quality < 3 && ver) {   // the links: each drawn solid by itself (one shape made of thousands is very slow to paint), then all faded together
      g.strokeStyle = 'rgb(196,176,255)'; g.lineWidth = 0.7;
      for (i = 0; i < L.length; i += 2 * quality) {
        j = L[i] * 3; var q = L[i + 1] * 3; if (!S[j + 2] || !S[q + 2]) continue;
        var ax = S[j], ay = S[j + 1], ex = S[q], ey = S[q + 1]; if ((ax < -2 && ex < -2) || (ay < -2 && ey < -2) || (ax > W + 2 && ex > W + 2) || (ay > H + 2 && ey > H + 2)) continue;
        if (HOME[L[i]] || HOME[L[i + 1]]) continue;       // suns and planets move: their links show when you or an agent look at them
        g.beginPath(); g.moveTo(ax, ay); g.lineTo(ex, ey); g.stroke();
      }
      g.globalCompositeOperation = 'destination-in'; g.fillStyle = 'rgba(0,0,0,' + (0.12 * (1 - 0.25 * lens)).toFixed(3) + ')'; g.fillRect(0, 0, W, H);
    }
    g.globalCompositeOperation = 'lighter';
    if (GL) GL.draw(u, lens); else for (var f = 0; f < SPR.length; f++) for (var pic = SPR[f].pic, n = SPR[f].from, end = SPR[f].to; n < end; n++) {
      i = PLAIN[n]; j = i * 3; var kk = S[j + 2]; if (!kk) continue;
      var s = SIZE[i] * (kk > 1 ? Math.sqrt(kk) : kk) * u, px = S[j], py = S[j + 1];
      if (px < -s || py < -s || px > W + s || py > H + s) continue;
      g.globalAlpha = Math.min(1, 0.45 + (kk - 0.75) * 0.9) * (kk > 9 ? Math.max(0, 1 - (kk - 9) / 28) : 1) * (LIT && !LIT[i] ? 1 - 0.45 * lens : 1);
      s *= 1.35; g.drawImage(pic, px - s / 2, py - s / 2, s, s);
    }
    g.globalAlpha = 1;
    if (BODY) sky(now, u, lens);
    holes(u);
    if (lens > 0.02 && lit) spot(lens, u);
    var show = lit && stop && stop.i === goal && way0(now) ? lens : 0; if (Math.abs(show - shownCard) > 0.02 || (!show && shownCard)) { shownCard = show; cardEl.style.opacity = show.toFixed(2); }
    mood(now, u);
    if (pulses.length) pulses = pulses.filter(function (p) { return now - p.t < LIFE; });
    for (i = 0; i < pulses.length; i++) pulse(pulses[i], now, u);
    // fade out at the edges instead of a hard cut
    g.globalAlpha = 1; g.globalCompositeOperation = 'destination-out';
    for (i = 0; i < edges.length; i++) { g.fillStyle = edges[i][0]; g.fillRect(edges[i][1], edges[i][2], edges[i][3], edges[i][4]); }
    g.globalCompositeOperation = 'source-over';
    // an old phone: draw less when a frame takes too long
    var cost = performance.now() - t0; if (busyRun && gapT > 55 && gapT < 1000) cost = Math.max(cost, gapT);
    cost = Math.min(cost, 120);                          // one hiccup says nothing about the phone
    slow = slow * 0.93 + cost * 0.07;
    if (slow > 30 && quality < 3) { if (now - raised < 600000) patience = Math.min(patience * 2, 1800000); quality++; slow = 12; calmSince = now; sharp(); }
    else if (slow > 10) calmSince = now;
    else if (quality > 1 && now - calmSince > patience) { quality--; raised = calmSince = now; sharp(); }      // it keeps up: back to full quality
    wake();
  }
  // The camera. An agent's note: glide to it, zoom in a bit, then on to the next one. Nothing going on: wander from note
  // to linked note, with a look at the whole galaxy now and then. A touch on the screen always comes first.
  function glide(k, to, time, dt) {   // a spring without overshoot: starts and stops softly
    var o = 2 / time, x = o * dt, e = 1 / (1 + x + 0.48 * x * x + 0.235 * x * x * x), d = cam[k] - to, t = (vel[k] + o * d) * dt;
    vel[k] = (vel[k] - o * t) * e; cam[k] = to + (d + t) * e;
  }
  function near(i) { var a = [], m; for (m = 0; m < L.length; m += 2) { if (L[m] === i) a.push(L[m + 1]); else if (L[m + 1] === i) a.push(L[m]); } return a; }
  function anyNote() {   // as Mindscape picks: of 64 random notes, the best linked one, with some luck
    var best = -1, top = -1, i;
    for (i = 0; i < 64; i++) { var q = Math.floor(Math.random() * N), w = (D[q] + 1) * (0.5 + Math.random()); if (been.indexOf(q) < 0 && w > top) { top = w; best = q; } }
    been.push(best); been = been.slice(-40); return best;
  }
  var KINDS = ['r', 'm', 'h', 'f'];
  function ago(t) { var m = Math.max(1, Math.round((Date.now() / 1000 - t) / 60)); return m < 60 ? m + ' min ago' : m < 2880 ? Math.round(m / 60) + ' h ago' : m < 86400 ? Math.round(m / 1440) + ' days ago' : Math.round(m / 43800) + ' months ago'; }
  function nextStop() {   // recent, most touched, hub, forgotten, and round again with other notes
    for (var i = 0; tour && tour.v === ver && i < 40; i++) {
      var k = KINDS[turn++ % 4], list = tour.s[k] || [];
      if (!list.length) continue;
      if (at[k] === undefined) at[k] = 0;
      var e = list[at[k]++ % list.length]; if (!(e[0] < N) || been.indexOf(e[0]) >= 0) continue;   // not one it has just shown
      been.push(e[0]);
      stop = { i: e[0], name: e[1], names: e[3] || [], text: k === 'r' ? 'Recent · changed ' + ago(e[2]) : k === 'm' ? 'Most touched · ' + e[2] + (e[2] === 1 ? ' time' : ' times') : k === 'h' ? 'Hub · ' + e[2] + ' links' : 'Forgotten · changed ' + ago(e[2]) };
      return e[0];
    }
    var q = anyNote(); stop = { i: q, name: '', names: [], text: '' }; return q;
  }
  var LEGS = ['note', 'hole', 'note', 'fly', 'whole'], STAY = { whole: 10000, hole: 9500, fly: 2300, note: 8500 };
  function leg() { return mode === 'wander' ? LEGS[Math.max(0, beat) % 5] : ''; }
  function target() { return leg() === 'hole' && DARK ? [DARK.x, DARK.y, DARK.z] : goal >= 0 && goal < N ? [Q[goal * 3], Q[goal * 3 + 1], Q[goal * 3 + 2]] : null; }
  function way0(now) { return mode === 'wander' && now - since > 700; }
  function light(i) { lit = {}; LIT = new Uint8Array(N); lit[i] = LIT[i] = 1; near(i).forEach(function (j) { lit[j] = LIT[j] = 1; }); if (GL) GL.marks(); }
  function idle(now) { mode = ''; goal = -1; since = now; active = now; }
  function camera(now, dt) {
    if (now - touched < 8000) { visits = []; if (mode === 'wander') idle(now); }
    while (visits.length > 5) visits.shift();          // a burst: skip ahead, do not lag behind
    if (visits.length && now >= visits[0].t && (mode !== 'agent' || now - since > 1100)) { goal = visits.shift().i; mode = 'agent'; since = now; }
    else if (mode === 'agent' && !visits.length && now - since > 6000) idle(now);
    else if (WANDER && N && (mode === 'wander' || !hole) && mode !== 'agent' && (mode === 'wander' || asked || (now - active > 10000 && now - touched > 30000))) {
      var first = mode !== 'wander';
      if (first) { mode = 'wander'; beat = -1; asked = false; }
      if (first || now - since > (hole ? 16000 : STAY[leg()])) {
        do beat++; while (leg() === 'hole' && !(DARK && HOLE)); since = now;       // a note, the black hole, another note, a flight past a third, the whole galaxy
        if (leg() === 'whole' || leg() === 'hole') goal = -1; else if (leg() === 'fly') goal = anyNote(); else { goal = nextStop(); light(goal); card(); }
      }
    }
    var dark = leg() === 'hole' && DARK, on = !!dark || (goal >= 0 && goal < N), fly = leg() === 'fly', x = dark ? dark.x : on ? Q[goal * 3] : 0, y = dark ? dark.y : on ? Q[goal * 3 + 1] : 0, z = dark ? dark.z : on ? Q[goal * 3 + 2] : 0;
    var way = Math.sqrt((x - cam[0]) * (x - cam[0]) + (y - cam[1]) * (y - cam[1]) + (z - cam[2]) * (z - cam[2])) / R, time = mode === 'agent' ? 0.55 : fly ? 1.3 : 1.05, s = dt / 1000;
    glide(0, x, time, s); glide(1, y, time, s); glide(2, z, time, s);
    // up close at the note; a little further out while it is still far, so the way there can be seen
    glide(3, !on ? 3.1 : dark ? 0.76 + Math.min(way * 0.6, 1) : mode === 'agent' ? 0.8 + Math.min(way * 0.6, 0.7) : fly ? 0.75 : 0.55 + Math.min(way * 0.8, 1), time * 0.8, s);
    glide(4, on ? 0 : 1, time, s); glide(5, mode === 'wander' && on && !fly && !dark ? 1 : 0, 0.7, s); glide(6, fly ? 0.38 : 0, 1.4, s);
    moving = Math.abs(vel[0]) + Math.abs(vel[1]) + Math.abs(vel[2]) > R * 0.01 || Math.abs(vel[3]) > 0.01 || cam[5] > 0.05;
    var el = btnEl; if (el.on !== WANDER) { el.on = WANDER; el.className = WANDER ? 'on' : ''; el.textContent = WANDER ? '❚❚ Wander' : '▶ Wander'; }
  }
  var turn = 0, beat = -1, asked = false, cardEl = document.getElementById('card'), shownCard = 0;
  var cardW = 0, cardAt = '';
  function card() { cardW = 0; cardEl.children[0].textContent = stop.name; cardEl.children[1].textContent = stop.text; }
  // the note Wander stopped at: its links, its neighbours' names and its own name beside it
  function spot(lens, u) {
    if (!stop) return;
    var i = stop.i, x = S[i * 3], y = S[i * 3 + 1], c = PAL[G[i] % PAL.length], j, m = 0;
    if (S[i * 3 + 2]) {
      g.strokeStyle = c; g.lineWidth = 1.1 * u; g.globalAlpha = 0.4 * lens; g.beginPath();
      for (j in lit) { if (+j !== i) { var dx = S[j * 3] - x, dy = S[j * 3 + 1] - y, dl = Math.sqrt(dx * dx + dy * dy) || 1, r0 = BODY && BODY[i] && BODY[i].at || 0; if (dl <= r0) continue; g.moveTo(x + dx / dl * r0, y + dy / dl * r0); g.lineTo(S[j * 3], S[j * 3 + 1]); if (++m > 60) break; } }
      g.stroke();
      var s = 34 * u, bd = BODY && BODY[i]; if (!bd) { g.globalAlpha = 0.85 * lens; g.drawImage(sprite(c, 1), x - s, y - s, s * 2, s * 2); }
      else if (!bd.sun) { g.globalAlpha = 0.8 * lens; g.strokeStyle = '#dfe8ff'; g.lineWidth = 1.2; g.beginPath(); g.arc(x, y, bd.at * (bd.ring ? 2.6 : 1.7), 0, 6.2832); g.stroke(); }
      g.globalCompositeOperation = 'source-over'; g.font = '12px Roboto, system-ui, sans-serif'; g.fillStyle = '#c3cee2'; g.globalAlpha = 0.75 * lens;
      stop.names.forEach(function (n) { var a = n[0] * 3; if (S[a + 2] && (Math.abs(S[a] - x) > 40 || Math.abs(S[a + 1] - y) > 34)) g.fillText(n[1], S[a] + 9 + (BODY && BODY[n[0]] ? (BODY[n[0]].at || 0) * (BODY[n[0]].ring ? 2.5 : 1.1) : 0), S[a + 1] + 4); });
      g.globalCompositeOperation = 'lighter'; g.globalAlpha = 1;
    }
    var left = x > W * 0.62, off = Math.max(26, BODY && BODY[i] ? BODY[i].at * (BODY[i].sun ? 1.5 : BODY[i].ring ? 2.6 : 1.7) + 10 : 0);
    var cw = cardW || (cardW = cardEl.offsetWidth), cx = left ? x - off - cw : x + off, cy = y - 20;
    if (cx < 6 || cx + cw > W - 6) { cx = Math.max(6, Math.min(W - 6 - cw, x - cw / 2)); cy = y + off; }   // no room beside the note: under it
    var put = 'translate(' + Math.round(cx) + 'px,' + Math.round(Math.max(6, Math.min(H - 60, cy))) + 'px)'; if (put !== cardAt) cardEl.style.transform = cardAt = put;
  }
  function pulse(p, now, u) {
    var a = now - p.t, x = S[p.i * 3], y = S[p.i * 3 + 1], k = Math.min(S[p.i * 3 + 2], 1.5), arrive = p.op === 'c' ? 1150 : p.from >= 0 ? TRAVEL : 0, m, e;
    if (a < 0 || !k) return;
    if (p.from >= 0 && a < TRAVEL * 2.4) {            // a comet from the agent's last note
      var fx = S[p.from * 3], fy = S[p.from * 3 + 1], mx = (fx + x) / 2 - (y - fy) * 0.18, my = (fy + y) / 2 + (x - fx) * 0.18;
      e = Math.min(a / TRAVEL, 1); e = e * e * (3 - 2 * e);
      var on = a < TRAVEL ? 1 : 1 - (a - TRAVEL) / (TRAVEL * 1.4), back = Math.min(0.62, 0.62 * on), px, py; g.lineCap = 'butt'; g.strokeStyle = p.c;
      for (m = 0; m <= 18; m++) {                       // the tail: thin and faint far behind, bright and wide at the head
        var q = Math.max(0, e - back * (1 - m / 18)), w = 1 - q, bx = w * w * fx + 2 * w * q * mx + q * q * x, by = w * w * fy + 2 * w * q * my + q * q * y;
        if (m) { g.globalAlpha = 0.75 * on * m * m / 324; g.lineWidth = (0.6 + 5.2 * m / 18) * u; g.beginPath(); g.moveTo(px, py); g.lineTo(bx, by); g.stroke(); }
        px = bx; py = by;
      }
      if (a < TRAVEL) { g.globalAlpha = 1; g.drawImage(sprite(p.c, 1), px - 17 * u, py - 17 * u, 34 * u, 34 * u); g.drawImage(sprite('#ffffff', 1), px - 8 * u, py - 8 * u, 16 * u, 16 * u); }
    }
    a -= arrive; if (a < 0) return;
    var life = Math.max(0, 1 - a / (LIFE - arrive));
    g.strokeStyle = p.c; g.lineWidth = 0.9 * u; g.globalAlpha = LINKGLOW * life; g.beginPath();   // its links glow faintly
    for (m = 0; m < p.to.length; m++) { g.moveTo(x, y); g.lineTo(S[p.to[m] * 3], S[p.to[m] * 3 + 1]); }
    g.stroke();
    var s = (46 + 14 * Math.sin(a / 260)) * u * k * (0.55 + 0.45 * life);
    g.globalAlpha = Math.min(1, life * 1.4); g.drawImage(sprite(p.c, 1), x - s, y - s, s * 2, s * 2);
    if (p.op === 'c') {                                // a new note is born: a supernova
      var f = Math.min(a / 160, 1) * Math.max(0, 1 - a / 1500), n;
      if (a < 1100) {
        f = Math.max(0, 1 - a / 1100); e = 1 - Math.pow(1 - Math.min(a / 260, 1), 3); g.globalCompositeOperation = 'source-over';
        [['#1b1145', 1.1], ['#ff6fb5', 1], ['#ffd84d', 0.78], ['#ffffff', 0.5]].forEach(function (c) { g.globalAlpha = Math.min(1, f * 2); g.fillStyle = c[0]; g.beginPath(); for (n = 0; n < 28; n++) { s = (n % 2 ? 34 : 66 + n * 37 % 30) * c[1] * e * u; g.lineTo(x + Math.cos(n * 0.2244 + 0.1) * s, y + Math.sin(n * 0.2244 + 0.1) * s); } g.closePath(); g.fill(); });
        g.globalCompositeOperation = 'lighter'; g.globalAlpha = 0.5 * f; g.fillStyle = '#fff'; g.beginPath(); for (n = 0; n < 40; n++) { s = n * 2.399; var l0 = (120 + n * 29 % 50) * u; g.moveTo(x + Math.cos(s) * l0, y + Math.sin(s) * l0); g.lineTo(x + Math.cos(s - 0.012) * W, y + Math.sin(s - 0.012) * W); g.lineTo(x + Math.cos(s + 0.012) * W, y + Math.sin(s + 0.012) * W); } g.fill();
        f = 0;
      }
      if (f > 0) { s = (60 + a * 0.12) * u; g.globalAlpha = f; g.drawImage(sprite('#cfe4ff', 1), x - s, y - s, s * 2, s * 2); g.lineCap = 'round'; g.strokeStyle = '#fff'; g.lineWidth = 1.6 * u; s *= 1.25; g.beginPath(); g.moveTo(x - s, y); g.lineTo(x + s, y); g.moveTo(x, y - s * 0.7); g.lineTo(x, y + s * 0.7); g.stroke(); }
      for (m = 0; m < 2; m++) { r = (a - m * 240) / 2600; if (r > 0 && r < 1) { e = 1 - (1 - r) * (1 - r); g.globalAlpha = (1 - r) * (m ? 0.4 : 0.9); g.strokeStyle = m ? '#ff9d5c' : '#a9d0ff'; g.lineWidth = (7 * (1 - r) + 0.8) * u; g.beginPath(); g.arc(x, y, (6 + e * 135) * u, 0, 6.2832); g.stroke(); } }
      for (n = 0; n < 26; n++) { r = a / (2600 + n * 97 % 1900); if (r < 1) { e = (1 - (1 - r) * (1 - r)) * (45 + n * 53 % 90) * u; var ang = n * 2.399; g.globalAlpha = (1 - r) * 0.95; s = (5 - 3 * r) * u; g.drawImage(sprite(n % 3 ? '#ffb978' : '#9cc8ff'), x + Math.cos(ang) * e - s, y + Math.sin(ang) * e - s, s * 2, s * 2); } }
      return;
    }
    var rings = p.op === 'r' ? 1 : 3;                  // one ring for a read, three for an edit
    for (m = 0; m < rings; m++) { var r = (a - m * 260) / 1300; if (r > 0 && r < 1) { g.globalAlpha = 1 - r; g.lineWidth = 2.2 * u; g.beginPath(); g.arc(x, y, (8 + r * 62) * u, 0, 6.2832); g.stroke(); } }
  }
  function tempo() { return 1; }
  var beatAt = 0, step = 9, late = 0, again = 0, rest = 60000;
  function tick(stamp) {              // 60 frames a second. Where a screen or a phone cannot keep that up, an even 30, which looks better than an uneven 45
    raf = 0; var gap = stamp - beatAt; if (gap >= 0 && gap < step) { raf = requestAnimationFrame(tick); return; }
    if (gap < 250) { if (step < 20) late += ((gap > 25 ? 1 : 0) - late) * 0.015; if (late > 0.45) { step = 29; late = 0; again = stamp + rest; rest = Math.min(rest * 2, 1800000); } }
    if (step > 20 && stamp > again) step = 9;
    beatAt = stamp; draw(stamp);
  }
  function wake() {
    if (raf || document.hidden) return;
    busyRun = true; raf = requestAnimationFrame(tick);
  }

  var NEIGHBOURS = /*PAGES*/['', '']/*END*/, two = null;
  var pts = {}, gap = 0, tap = 0;
  function ids() { return Object.keys(pts); }
  function mid() { var k = ids(); return (pts[k[0]].x + pts[k[1]].x) / 2; }
  function dist() { var k = ids(), a = pts[k[0]], b = pts[k[1]]; return Math.sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)) || 1; }
  cv.addEventListener('pointerdown', function (e) {
    pts[e.pointerId] = { x: e.clientX, y: e.clientY }; try { cv.setPointerCapture(e.pointerId); } catch (_) {} gap = 0; two = null;
    if (ids().length === 2) { gap = dist(); two = { x: mid(), gap: gap, as: '' }; }
    var n = performance.now(); if (ids().length === 1 && n - tap < 300) { zoom = 1; pitch = TILT; goal = -1; mode = ''; asked = false; } tap = n; touched = n; wake(); });
  cv.addEventListener('pointermove', function (e) {
    var p = pts[e.pointerId]; if (!p) return;
    var dx = e.clientX - p.x, dy = e.clientY - p.y, n = ids().length; p.x = e.clientX; p.y = e.clientY; touched = performance.now();
    if (n === 1) { yaw += dx * 0.006; pitch = Math.max(-1.5, Math.min(1.5, pitch + dy * 0.005)); }
    else if (n === 2 && two) {
      // two fingers: moving together sideways changes the page, moving apart or together zooms
      var d = dist(), far = mid() - two.x, apart = Math.abs(d - two.gap);
      if (!two.as) {
        if (apart > 28 && apart > Math.abs(far)) { two.as = 'zoom'; gap = d; }
        else if (Math.abs(far) > 45) { two.as = 'page'; var to = NEIGHBOURS[far < 0 ? 1 : 0]; if (to) phonebox.goto(to); }
        return;
      }
      if (two.as !== 'zoom') return;
      if (gap) zoom = Math.max(0.5, Math.min(6, zoom * d / gap)); gap = d; }
    wake();
  });
  document.getElementById('btn').addEventListener('click', function () {
    var now = performance.now(); WANDER = !WANDER; touched = -1e9; zoom = 1; pitch = TILT;
    if (WANDER) asked = true; else if (mode === 'wander') idle(now);
    wake();
  });
  ['pointerup', 'pointercancel'].forEach(function (t) { cv.addEventListener(t, function (e) { delete pts[e.pointerId]; gap = 0; two = null; }); });
  addEventListener('wheel', function (e) { zoom = Math.max(0.5, Math.min(6, zoom * (e.deltaY < 0 ? 1.1 : 0.9))); touched = performance.now(); wake(); });
  addEventListener('resize', function () { size(); wake(); });
  document.addEventListener('visibilitychange', wake);
  size(); GL = layer(); wake();
  phonebox.on('push', function (all) {
    var a = all && all['mindscape-graph'], b = all && all['mindscape-pulse'], c = all && all['mindscape-tour'];
    if (a) graph(a.data);
    if (c && c.data && c.data.s && (!tour || c.at !== tourAt)) { var had = tour && tour.v === c.data.v && Object.keys(NEW).join(); tour = c.data; tourAt = c.at; if (had !== (tour.n || []).slice().sort(function (p, q) { return p - q; }).join()) { NEW = {}; fresh(); } }
    if (b) onPulse(b.data);
  });
})();
</script>
MINDSCAPE_EOF

cat > "$DIR/app.c" <<'MINDSCAPE_EOF'
// PhoneBox Mindscape: a small background app that runs bridge.py, so macOS asks about this app and not about all of Python.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
static volatile sig_atomic_t stopping = 0;
static volatile pid_t child = 0;
static void stop(int s) { (void)s; stopping = 1; if (child > 0) kill(child, SIGTERM); }
static int line(const char *dir, const char *name, char *out, size_t n) {
  char p[PATH_MAX];
  snprintf(p, sizeof p, "%s/%s", dir, name);
  FILE *f = fopen(p, "r");
  if (!f) return 0;
  int ok = fgets(out, (int)n, f) != NULL;
  fclose(f);
  if (ok) out[strcspn(out, "\n")] = 0;
  return ok && out[0];
}
int main(void) {
  char raw[PATH_MAX], dir[PATH_MAX], py[PATH_MAX], vault[PATH_MAX], bridge[PATH_MAX + 16], logp[PATH_MAX];
#ifdef __APPLE__
  uint32_t n = sizeof raw;
  if (_NSGetExecutablePath(raw, &n)) return 1;
#else
  strcpy(raw, "/proc/self/exe");
#endif
  if (!realpath(raw, dir)) return 1;
  for (int i = 0; i < 4; i++) {  // <dir>/PhoneBox Mindscape.app/Contents/MacOS/phonebox-mindscape
    char *s = strrchr(dir, '/');
    if (!s) return 1;
    *s = 0;
  }
  if (!line(dir, "python.txt", py, sizeof py) || !line(dir, "vault.txt", vault, sizeof vault)) return 1;
  const char *home = getenv("HOME");
  snprintf(logp, sizeof logp, "%s/Library/Logs/phonebox-mindscape.log", home ? home : "/tmp");
  int fd = open(logp, O_WRONLY | O_CREAT | O_APPEND, 0600);
  if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
  snprintf(bridge, sizeof bridge, "%s/bridge.py", dir);
  signal(SIGTERM, stop);
  signal(SIGINT, stop);
  DIR *d = opendir(vault);  // macOS asks here, and this call waits for the answer
  if (d) { (void)readdir(d); closedir(d); }
  else fprintf(stderr, "vault: %s\n", strerror(errno));
  while (!stopping) {
    pid_t p = fork();
    if (p == 0) { signal(SIGTERM, SIG_DFL); signal(SIGINT, SIG_DFL); execl(py, py, bridge, (char *)NULL); _exit(127); }
    child = p;
    if (stopping && p > 0) kill(p, SIGTERM);
    if (p > 0) while (waitpid(p, NULL, 0) < 0 && errno == EINTR) {}
    child = 0;
    for (int i = 0; i < 10 && !stopping; i++) sleep(1);
  }
  return 0;
}
MINDSCAPE_EOF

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

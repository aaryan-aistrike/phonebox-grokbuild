#!/bin/bash
# Mindscape on PhoneBox (Mac). Shows the Obsidian vault as a live galaxy on the phone panel, lit up by Agent Pulse.
#   bash phonebox-mindscape.sh                 install or update
#   bash phonebox-mindscape.sh --folders-only  captions show the folder, never the note's name
#   bash phonebox-mindscape.sh --no-jump       the phone does not switch to the page by itself
#   bash phonebox-mindscape.sh --no-wander     the camera rests on the whole galaxy when nothing happens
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
        room = MAX_GRAPH - 300 - (len(xyz) + len(grp)) * 4 // 3
        if room < 0:
            raise ValueError("the vault has too many notes for one PhoneBox value (%d)" % len(names))
        ed = ed[:room * 3 // 16]
        lnk = b"".join(struct.pack("<2H", self.index[a], self.index[b]) for a, b in ed)
        b64 = lambda b: base64.b64encode(b).decode()
        body = {"n": len(names), "p": b64(xyz), "g": b64(grp), "l": b64(lnk)}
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
                        call(api, "POST", "/api/push/mindscape-live?ttl=%d" % PULSE_TTL, who + " is in your vault")
                    waiting = False
                if down:
                    log("PhoneBox is back")
                down = False
            except OSError as e:
                retry = now + 5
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
        shown = [p.get("id") for p in pages if p.get("enabled") is not False]
        i = shown.index(PAGE) if PAGE in shown else 0
        near = [shown[i - 1], shown[(i + 1) % len(shown)]] if len(shown) > 1 else ["", ""]   # wraps round
        w = next(w for p in pages if p.get("id") == PAGE for w in p["widgets"] if w.get("id") == "mindscape-graph")
        w["options"]["html"] = html.replace("/*WANDER*/true/*END*/", "false" if os.environ.get("MINDSCAPE_WANDER") == "0" else "true").replace("/*PAGES*/['', '']/*END*/", json.dumps(near))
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
  var tourAt = 0, WANDER = /*WANDER*/true/*END*/, cam = [0, 0, 0, 3.1, 1, 0, 0], vel = [0, 0, 0, 0, 0, 0, 0], tour = null, at = {}, stop = null, lit = null, goal = -1, mode = '', since = 0, active = 0, stops = 0, been = [], visits = [], moving = false;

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
  var BODY = null, ORDER = [], NEW = {}, art = {};
  function canvas(z) { var c = document.createElement('canvas'); c.width = c.height = z; return c; }
  function dice(n) { var v = n * 48271 % 2147483647 || 1; return function () { v = v * 48271 % 2147483647; return v / 2147483647; }; }
  function tone(hex, k) { var n = parseInt(hex.slice(1), 16), f = function (v) { return Math.round(k < 0 ? v * (1 + k) : v + (255 - v) * k); }; return 'rgb(' + f(n >> 16) + ',' + f(n >> 8 & 255) + ',' + f(n & 255) + ')'; }
  // a planet lit from the right; it is turned so that this side faces its sun
  function planet(col, style, seed) {
    var key = 'p' + col + style + seed; if (art[key]) return art[key];
    var z = 112, m = z / 2, rad = 44, c = canvas(z), x = c.getContext('2d'), rnd = dice(seed * 977 + style * 131 + 7), i, y, q;
    q = x.createRadialGradient(m, m, rad * 0.9, m, m, m); q.addColorStop(0, rgba(col, 0.34)); q.addColorStop(0.45, rgba(col, 0.09)); q.addColorStop(1, rgba(col, 0)); x.fillStyle = q; x.fillRect(0, 0, z, z);   // air
    x.save(); x.beginPath(); x.arc(m, m, rad, 0, 6.2832); x.clip();
    x.fillStyle = tone(col, -0.12); x.fillRect(0, 0, z, z);
    if (style === 0) {                                  // a gas giant: bands and a storm
      for (y = m - rad; y < m + rad;) { var h = 4 + rnd() * 9; x.fillStyle = tone(col, rnd() * 0.75 - 0.4); x.beginPath(); x.moveTo(0, y); x.quadraticCurveTo(m, y + 5, z, y); x.lineTo(z, y + h + 1); x.quadraticCurveTo(m, y + h + 6, 0, y + h + 1); x.fill(); y += h; }
      x.fillStyle = tone(col, 0.6); x.beginPath(); x.ellipse(m + 10, m + 14, 10, 5, 0.1, 0, 6.2832); x.fill(); x.fillStyle = tone(col, -0.3); x.beginPath(); x.ellipse(m + 10, m + 14, 6, 2.6, 0.1, 0, 6.2832); x.fill();
    } else if (style === 1) {                           // rock with craters
      for (i = 0; i < 26; i++) { x.fillStyle = tone(col, rnd() * 0.5 - 0.35); x.globalAlpha = 0.45; x.beginPath(); x.arc(rnd() * z, rnd() * z, 5 + rnd() * 13, 0, 6.2832); x.fill(); }
      for (i = 0; i < 13; i++) { var cx = rnd() * z, cy = rnd() * z, cr = 2 + rnd() * 7; x.globalAlpha = 0.7; x.fillStyle = tone(col, -0.45); x.beginPath(); x.arc(cx, cy, cr, 0, 6.2832); x.fill(); x.strokeStyle = tone(col, 0.35); x.lineWidth = 1.2; x.beginPath(); x.arc(cx, cy, cr, 1.8, 4.4); x.stroke(); }
    } else if (style === 2) {                           // ocean, land and clouds
      x.fillStyle = tone(col, -0.35); x.fillRect(0, 0, z, z);
      for (i = 0; i < 6; i++) { var lx = rnd() * z, ly = rnd() * z; x.fillStyle = tone(col, 0.18 + rnd() * 0.2); for (y = 0; y < 7; y++) { x.beginPath(); x.arc(lx + rnd() * 26 - 13, ly + rnd() * 20 - 10, 4 + rnd() * 7, 0, 6.2832); x.fill(); } }
      x.strokeStyle = '#fff'; x.globalAlpha = 0.5; for (i = 0; i < 7; i++) { x.lineWidth = 1.5 + rnd() * 3; y = rnd() * z; x.beginPath(); x.moveTo(rnd() * 40, y); x.quadraticCurveTo(m, y + rnd() * 18 - 9, 60 + rnd() * 50, y + rnd() * 8 - 4); x.stroke(); }
    } else {                                            // ice: pale, cracked, with a cap
      x.fillStyle = tone(col, 0.5); x.fillRect(0, 0, z, z);
      for (i = 0; i < 12; i++) { x.strokeStyle = tone(col, -0.1); x.globalAlpha = 0.5; x.lineWidth = 0.8 + rnd() * 1.4; x.beginPath(); x.moveTo(rnd() * z, rnd() * z); x.lineTo(rnd() * z, rnd() * z); x.stroke(); }
      x.globalAlpha = 0.9; x.fillStyle = '#fff'; x.beginPath(); x.ellipse(m, m - rad, 26, 11, 0, 0, 6.2832); x.fill();
    }
    x.globalAlpha = 1;                                  // cel shading: flat steps of shade, a clean highlight, an ink line
    [[0.66, 0.26], [0.30, 0.5]].forEach(function (k) { x.fillStyle = 'rgba(38,16,104,' + k[1] + ')'; x.beginPath(); x.arc(m, m, rad + 3, 0, 6.2832); x.arc(m + rad * k[0], m, rad * 1.12, 0, 6.2832, true); x.fill('evenodd'); });
    x.fillStyle = 'rgba(255,255,255,.92)'; x.beginPath(); x.ellipse(m + rad * 0.52, m - rad * 0.38, 9, 5, 0.9, 0, 6.2832); x.fill(); x.beginPath(); x.arc(m + rad * 0.72, m - rad * 0.08, 2.6, 0, 6.2832); x.fill();
    x.restore(); x.strokeStyle = '#1b1145'; x.lineWidth = 7; x.beginPath(); x.arc(m, m, rad, 0, 6.2832); x.stroke();
    x.strokeStyle = tone(col, 0.55); x.lineWidth = 2; x.beginPath(); x.arc(m, m, rad + 4.5, -1.1, 1.1); x.stroke(); return art[key] = c;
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
    by.sort(function (a, b) { return D[b] - D[a]; }); BODY = {}; ORDER = [];
    suns = by.slice(0, 6).filter(function (i) { return D[i] >= 12; });
    suns.forEach(function (i, n) { BODY[i] = { i: i, sun: 1, r: 6.5 + Math.min(Math.sqrt(D[i]), 16) * 0.5, seed: n }; });
    by.slice(suns.length, 90).forEach(function (i) { if (D[i] >= 5) BODY[i] = { i: i, r: 2.3 + Math.min(Math.sqrt(D[i]), 9) * 0.42 }; });
    for (i in NEW) if (+i < N) { i = +i; if (!BODY[i]) BODY[i] = { i: i, r: 2.7 + Math.min(Math.sqrt(D[i]), 6) * 0.3 }; BODY[i].ring = 1; }
    for (i in BODY) {
      var b = BODY[i], best = 1e18; b.tilt = (b.i * 37 % 100) / 100 - 0.75; ORDER.push(b); if (b.sun) continue;
      b.pic = planet(PAL[G[b.i] % PAL.length], (G[b.i] + 3) % 4, b.i % 4);
      suns.forEach(function (q) { var a = P[q * 3] - P[b.i * 3], c = P[q * 3 + 1] - P[b.i * 3 + 1], d = P[q * 3 + 2] - P[b.i * 3 + 2], w = a * a + c * c + d * d; if (w < best) { best = w; b.lit = q; } });
    }
  }
  function ring(x, y, r, tilt, front) {
    g.lineCap = 'butt';
    [[1.55, 0.20, 0.85], [1.86, 0.30, 0.6], [2.2, 0.16, 0.4]].forEach(function (q) {
      g.globalAlpha = q[2]; g.strokeStyle = q[0] === 1.86 ? '#fff0b8' : '#ff9ecb'; g.lineWidth = Math.max(0.7, r * q[1]);
      g.beginPath(); g.ellipse(x, y, r * q[0], r * q[0] * 0.3, tilt, front ? 0 : Math.PI, front ? Math.PI : 6.2832); g.stroke();
    });
  }
  var flare = null, lastBorn = -1e9;
  function sky(now, u, lens) {
    flare = null;
    ORDER.sort(function (a, b) { return S[a.i * 3 + 2] - S[b.i * 3 + 2]; });
    ORDER.forEach(function (b) {
      var k = S[b.i * 3 + 2], x = S[b.i * 3], y = S[b.i * 3 + 1]; if (!k || k > 30) return;
      var r = b.r * u * (k > 1 ? Math.pow(k, 0.8) : k), m = r * 5; if (x < -m || y < -m || x > W + m || y > H + m) return;
      var fade = lit && !lit[b.i] ? 1 - 0.4 * lens : 1;
      b.at = r;
      if (b.sun) {
        var hot = 0; pulses.forEach(function (p) { if (p.i === b.i && now > p.t) hot = Math.max(hot, 1 - (now - p.t) / LIFE); });   // it flares when an agent opens it
        var c = r * (3.1 + 0.18 * Math.sin(now / 1700 + b.seed) + hot * 1.3);
        g.globalCompositeOperation = 'lighter'; g.globalAlpha = 0.8 * fade; g.drawImage(corona(0), x - c, y - c, c * 2, c * 2);
        if (r > 5) for (m = 1; m < 3; m++) { g.save(); g.translate(x, y); g.rotate(now / (m === 1 ? 23000 : -31000) + b.seed); g.globalAlpha = 0.75 * fade; g.drawImage(corona(m), -c * 0.95, -c * 0.95, c * 1.9, c * 1.9); g.restore(); }
        g.globalCompositeOperation = 'source-over'; g.globalAlpha = 1; if (b.ring) ring(x, y, r, b.tilt, 0);
        g.globalAlpha = 1; g.drawImage(sun(), x - r, y - r, r * 2, r * 2); if (r > 9 && (!flare || r > flare.r) && x > 0 && x < W && y > 0 && y < H) flare = { x: x, y: y, r: r };
      } else {
        g.globalCompositeOperation = 'source-over'; if (b.ring) ring(x, y, r, b.tilt, 0);
        var z = r * 112 / 88, a = b.lit === undefined ? 0 : Math.atan2(S[b.lit * 3 + 1] - y, S[b.lit * 3] - x);
        g.save(); g.translate(x, y); g.rotate(a); g.globalAlpha = 0.55 + 0.45 * fade; g.drawImage(b.pic, -z, -z, z * 2, z * 2); g.restore();
      }
      if (b.ring) ring(x, y, r, b.tilt, 1);
    });
    g.globalCompositeOperation = 'lighter'; g.globalAlpha = 1;
    if (flare) [[0.45, 9, '#ffb0dc'], [0.8, 20, '#8fd8ff'], [1.25, 12, '#ffe08a'], [1.6, 30, '#c9a0ff'], [1.9, 14, '#8fffe0']].forEach(function (q) {
      var x = flare.x + (W / 2 - flare.x) * q[0], y = flare.y + (H / 2 - flare.y) * q[0], far = Math.min(1, (Math.abs(flare.x - W / 2) + Math.abs(flare.y - H / 2)) / 90), n;
      g.globalAlpha = 0.17 * far; g.fillStyle = q[2]; g.beginPath(); for (n = 0; n < 6; n++) g.lineTo(x + Math.cos(n * 1.0472 + 0.3) * q[1] * u, y + Math.sin(n * 1.0472 + 0.3) * q[1] * u); g.fill();
    });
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
    for (n = 0; n < 12; n++) { a = Math.sin(now / (900 + n * 130) + n * 2.1); if (a > 0.2) { g.globalAlpha = (a - 0.2) * 0.8; g.beginPath(); g.arc((n * 0.618 + 0.07) % 1 * W, (n * 0.377 + 0.05) % 1 * H, (0.8 + n % 3 * 0.5) * u, 0, 6.2832); g.fill(); } }
    a = now % 11000; if (a < 900) { n = Math.floor(now / 11000) * 0.37 % 1; q = a / 900; var x = W * (0.25 + n * 0.7) - q * W * 0.3, y = H * 0.06 + n * H * 0.12 + q * H * 0.26, k = g.createLinearGradient(x, y, x + W * 0.13, y - H * 0.113); k.addColorStop(0, '#fff'); k.addColorStop(1, 'rgba(255,170,220,0)'); g.strokeStyle = k; g.lineWidth = 2.2 * u; g.globalAlpha = Math.sin(q * 3.14); g.beginPath(); g.moveTo(x, y); g.lineTo(x + W * 0.13, y - H * 0.113); g.stroke(); g.beginPath(); g.arc(x, y, 1.8 * u, 0, 6.2832); g.fill(); }
    g.globalAlpha = 1;
  }
  var painted = {};
  function nebula(x) {
    x.imageSmoothingEnabled = true; x.imageSmoothingQuality = 'high';
    if (painted.key === W + 'x' + H) { x.drawImage(painted.c, 0, 0, W, H); return; }
    var w = 240, h = Math.max(60, Math.min(420, Math.round(240 * H / W))), c = document.createElement('canvas'), t = 64, grid = new Float32Array(t * t), rnd = dice(91), i, px, py; c.width = w; c.height = h;
    if (h > 240) { w = Math.round(240 * W / H); h = 240; c.width = w; c.height = h; }
    for (i = 0; i < t * t; i++) grid[i] = rnd();
    var noise = function (a, b) { var ix = Math.floor(a), iy = Math.floor(b), fx = a - ix, fy = b - iy; fx = fx * fx * (3 - 2 * fx); fy = fy * fy * (3 - 2 * fy); var r0 = (iy & 63) * t, r1 = (iy + 1 & 63) * t, c0 = ix & 63, c1 = ix + 1 & 63; return (grid[r0 + c0] * (1 - fx) + grid[r0 + c1] * fx) * (1 - fy) + (grid[r1 + c0] * (1 - fx) + grid[r1 + c1] * fx) * fy; };
    var cloud = function (a, b) { return noise(a, b) * 0.5 + noise(a * 2.03 + 7, b * 2.03 + 3) * 0.26 + noise(a * 4.1 + 1, b * 4.1 + 9) * 0.14 + noise(a * 8.2 + 5, b * 8.2) * 0.1; };
    var step = function (lo, hi, v) { v = Math.max(0, Math.min(1, (v - lo) / (hi - lo))); return v * v * (3 - 2 * v); }, paint = function (v) { return v * 0.45 + Math.round(v * 5) / 5 * 0.55; };   // half stepped, like painted layers
    var y = c.getContext('2d'), im = y.createImageData(w, h), d = im.data, k = 0, z = 3.1 / Math.max(w, h);
    for (py = 0; py < h; py++) for (px = 0; px < w; px++) {
      var a = px * z, b = py * z, wx = cloud(a + 11, b + 4), wy = cloud(a + 3, b + 17), v = cloud(a * 1.5 + wx * 2.1, b * 1.5 + wy * 2.1), v2 = cloud(a * 1.3 + wy * 2.4 + 20, b * 1.3 + wx * 1.8 + 31), lane = step(0.5, 0.64, cloud(a * 2.6 + wx * 2.6 + 40, b * 2.6 + 12));
      var band = Math.exp(-Math.pow((py / h - 0.5 + (px / w - 0.5) * 0.55) * 2.1, 2)), pink = paint(step(0.4, 0.68, v)) * (0.35 + 0.75 * band), blue = paint(step(0.42, 0.7, v2)) * (1.05 - 0.45 * band), core = step(0.6, 0.76, v) * band, f = 1 - 0.42 * lane * band, u = px / w;
      d[k++] = (24 + 26 * u + pink * 150 + blue * 8 + core * 60) * f; d[k++] = (22 + 8 * (1 - u) + pink * 42 + blue * 92 + core * 64) * f; d[k++] = (88 + 22 * u + pink * 92 + blue * 108 + core * 40) * f; d[k++] = 255;
    }
    y.putImageData(im, 0, 0); painted = { key: W + 'x' + H, c: c }; x.drawImage(c, 0, 0, W, H);
  }
  function size() {
    W = innerWidth; H = innerHeight; dpr = Math.min(devicePixelRatio || 1, quality > 1 ? 1 : 1.5);
    cv.width = W * dpr; cv.height = H * dpr; bg.width = W; bg.height = H;
    var f = Math.min(W, H) * 0.07;
    edges = [edge(0, 0, 0, f, 0, 0, W, f), edge(0, H, 0, H - f, 0, H - f, W, f), edge(0, 0, f, 0, 0, 0, f, H), edge(W, 0, W - f, 0, W - f, 0, f, H)];
    fit();
    // deep space, painted once: a nebula from layered noise in anime colours, stars, sparkles and a far galaxy
    var x = bg.getContext('2d'), rnd = dice(23), q, i, n, m;
    nebula(x);
    for (i = 0; i < 420; i++) { n = rnd(); x.fillStyle = (n < 0.6 ? 'rgba(255,255,255,' : n < 0.8 ? 'rgba(255,196,236,' : 'rgba(170,236,255,') + (0.2 + rnd() * 0.65) + ')'; m = rnd() < 0.14 ? 2 : 1; x.fillRect(rnd() * W, rnd() * H, m, m); }
    var GS = Math.min(W, H * 1.2); x.save(); x.translate(W * (W > H ? 0.86 : 0.74), H * 0.2); x.rotate(-0.5); x.scale(1, 0.42);                  // a spiral galaxy far away
    q = x.createRadialGradient(0, 0, 0, 0, 0, GS * 0.17); q.addColorStop(0, 'rgba(255,246,214,.95)'); q.addColorStop(0.16, 'rgba(255,196,226,.6)'); q.addColorStop(1, 'rgba(150,120,255,0)'); x.fillStyle = q; x.beginPath(); x.arc(0, 0, GS * 0.17, 0, 6.2832); x.fill();
    for (i = 0; i < 260; i++) { n = rnd(); m = (i % 2) * Math.PI + n * 5.6 + (rnd() - 0.5) * 0.5; var gr = GS * (0.02 + n * 0.17); x.fillStyle = 'rgba(' + (i % 3 ? '214,226,255,' : '255,176,226,') + (0.75 - n * 0.55) + ')'; x.fillRect(Math.cos(m) * gr, Math.sin(m) * gr, 1.4, 2.4); }
    x.restore();
    // plain round stars only: a four-pointed star is always a note
    ['#ffffff', '#ffd3ee', '#a9ecff', '#fff0b0'].forEach(function (c) { for (i = 0; i < 9; i++) { var sx = rnd() * W, sy = rnd() * H, a = Math.min(W, H) * (0.008 + rnd() * 0.016); q = x.createRadialGradient(sx, sy, 0, sx, sy, a); q.addColorStop(0, '#fff'); q.addColorStop(0.2, rgba(c, 0.6)); q.addColorStop(1, rgba(c, 0)); x.fillStyle = q; x.fillRect(sx - a, sy - a, a * 2, a * 2); } });
    // blend into the panel at the border
    x.globalCompositeOperation = 'destination-out'; [[0, 0, 0, f, 0, 0, W, f], [0, H, 0, H - f, 0, H - f, W, f], [0, 0, f, 0, 0, 0, f, H], [W, 0, W - f, 0, W - f, 0, f, H]].forEach(function (e) { q = x.createLinearGradient(e[0], e[1], e[2], e[3]); q.addColorStop(0, '#000'); q.addColorStop(1, 'rgba(0,0,0,0)'); x.fillStyle = q; x.fillRect(e[4], e[5], e[6], e[7]); }); x.globalCompositeOperation = 'source-over';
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
      N = d.n; G = bytes(d.g); L = l; P = new Float32Array(N * 3); D = new Uint16Array(N); S = new Float32Array(N * 3);
      var cx = 0, cy = 0, cz = 0, r = [];
      for (i = 0; i < N; i++) { cx += p[i * 3]; cy += p[i * 3 + 1]; cz += p[i * 3 + 2]; }
      cx /= N || 1; cy /= N || 1; cz /= N || 1;
      for (i = 0; i < N; i++) { var a = P[i * 3] = p[i * 3] - cx, b = P[i * 3 + 1] = p[i * 3 + 1] - cy, c = P[i * 3 + 2] = p[i * 3 + 2] - cz; r.push(Math.sqrt(a * a + b * b + c * c)); }
      r.sort(function (a, b) { return a - b; }); R = r[Math.floor(N * 0.97)] || 1;   // a few far notes do not shrink the rest
      for (i = 0; i < l.length; i++) D[l[i]]++;
      if (ver) { pulses = []; lastOf = {}; }
      visits = []; been = []; goal = -1; mode = ''; lit = null; stop = null;
      fit(); NEW = {}; ver = d.v; fresh(); msg.style.display = 'none';
    } catch (e) { msg.textContent = 'The graph could not be read'; }
  }
  // the other ends of a note's links
  function ends(i) {
    var all = [], m;
    for (m = 0; m < L.length; m += 2) { if (L[m] === i) all.push(L[m + 1]); else if (L[m + 1] === i) all.push(L[m]); }
    return all;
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

  var lastT = 0, slow = 0, busyRun = false, timer = 0, raf = 0;
  function draw(now) {
    raf = 0;
    var gapT = now - lastT, dt = Math.min(gapT, 100), t0 = performance.now(); lastT = now;
    if (now - touched > 2500) yaw += dt * (0.00006 + 0.00007 * cam[5]);
    if (now - touched > 30000) { zoom += (1 - zoom) * dt * 0.0015; pitch += (TILT - pitch) * dt * 0.0015; }
    var sy = Math.sin(yaw), cyw = Math.cos(yaw), sp = Math.sin(pitch - cam[6]), cp = Math.cos(pitch - cam[6]);
    camera(now, dt);
    var eye = cam[3], unit = FIT * zoom, my0 = H / 2 - MID * zoom * cam[4], lens = Math.max(0, Math.min(1, cam[5])), i, j;
    for (i = 0; i < N; i++) {
      var x = P[i * 3] - cam[0], y = P[i * 3 + 1] - cam[1], z = P[i * 3 + 2] - cam[2], x1 = x * cyw + z * sy, z1 = z * cyw - x * sy, y1 = y * cp - z1 * sp, z2 = z1 * cp + y * sp;
      var deep = eye - z2 / R, k = 3.1 / Math.max(deep, 0.05);
      S[i * 3] = W / 2 + x1 * unit * k; S[i * 3 + 1] = my0 - y1 * unit * k; S[i * 3 + 2] = deep < 0.08 ? 0 : k;   // 0: behind the camera
    }
    g.setTransform(dpr, 0, 0, dpr, 0, 0); g.clearRect(0, 0, W, H);
    if (L && quality < 3 && ver) {
      g.strokeStyle = 'rgba(196,176,255,' + (0.12 * (1 - 0.25 * lens)).toFixed(3) + ')'; g.lineWidth = 0.7; g.beginPath();
      for (i = 0; i < L.length; i += 2 * quality) { j = L[i] * 3; var q = L[i + 1] * 3; if (!S[j + 2] || !S[q + 2]) continue; g.moveTo(S[j], S[j + 1]); g.lineTo(S[q], S[q + 1]); }
      g.stroke();
    }
    g.globalCompositeOperation = 'lighter';
    var u = Math.max(0.75, Math.min(W, H) / 420) * Math.sqrt(zoom);
    for (i = 0; i < N; i++) {
      var kk = S[i * 3 + 2]; if (!kk || (BODY && BODY[i])) continue;
      var s = (3.4 + Math.min(Math.sqrt(D[i]), 9) * 1.5) * (kk > 1 ? Math.sqrt(kk) : kk) * u, px = S[i * 3], py = S[i * 3 + 1];
      if (px < -s || py < -s || px > W + s || py > H + s) continue;
      g.globalAlpha = Math.min(1, 0.45 + (kk - 0.75) * 0.9) * (kk > 9 ? Math.max(0, 1 - (kk - 9) / 28) : 1) * (lit && !lit[i] ? 1 - 0.45 * lens : 1);
      s *= 1.35; g.drawImage(twinkle(PAL[G[i] % PAL.length]), px - s / 2, py - s / 2, s, s);
    }
    g.globalAlpha = 1;
    if (BODY) sky(now, u, lens);
    if (lens > 0.02 && lit) spot(lens, u);
    var show = lit && stop && stop.i === goal && way0(now) ? lens : 0; if (Math.abs(show - shownCard) > 0.02 || (!show && shownCard)) { shownCard = show; cardEl.style.opacity = show.toFixed(2); }
    mood(now, u);
    pulses = pulses.filter(function (p) { return now - p.t < LIFE; });
    for (i = 0; i < pulses.length; i++) pulse(pulses[i], now, u);
    // fade out at the edges instead of a hard cut
    g.globalAlpha = 1; g.globalCompositeOperation = 'destination-out';
    for (i = 0; i < edges.length; i++) { g.fillStyle = edges[i][0]; g.fillRect(edges[i][1], edges[i][2], edges[i][3], edges[i][4]); }
    g.globalCompositeOperation = 'source-over';
    // an old phone: draw less when a frame takes too long
    var cost = performance.now() - t0; if (busyRun && gapT > 55 && gapT < 1000) cost = Math.max(cost, gapT);
    slow = slow * 0.93 + cost * 0.07;
    if (slow > 30 && quality < 3) { quality++; slow = 12; size(); }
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
  function way0(now) { return mode === 'wander' && now - since > 700; }
  function light(i) { lit = {}; lit[i] = 1; near(i).forEach(function (j) { lit[j] = 1; }); }
  function idle(now) { mode = ''; goal = -1; since = now; active = now; }
  function camera(now, dt) {
    if (now - touched < 8000) { visits = []; if (mode === 'wander') idle(now); }
    while (visits.length > 5) visits.shift();          // a burst: skip ahead, do not lag behind
    if (visits.length && now >= visits[0].t && (mode !== 'agent' || now - since > 1100)) { goal = visits.shift().i; mode = 'agent'; since = now; }
    else if (mode === 'agent' && !visits.length && now - since > 6000) idle(now);
    else if (WANDER && N && mode !== 'agent' && (mode === 'wander' || asked || (now - active > 10000 && now - touched > 30000))) {
      var first = mode !== 'wander';
      if (first) { mode = 'wander'; beat = -1; asked = false; }
      if (first || now - since > (beat % 7 === 6 ? 7000 : beat % 7 > 3 ? 2300 : 8500)) {
        beat++; since = now;                           // four notes, a flight past three more, then the whole galaxy
        if (beat % 7 === 6) goal = -1; else if (beat % 7 > 3) goal = anyNote(); else { goal = nextStop(); light(goal); card(); }
      }
    }
    var on = goal >= 0 && goal < N, fly = mode === 'wander' && beat % 7 > 3, x = on ? P[goal * 3] : 0, y = on ? P[goal * 3 + 1] : 0, z = on ? P[goal * 3 + 2] : 0;
    var way = Math.sqrt((x - cam[0]) * (x - cam[0]) + (y - cam[1]) * (y - cam[1]) + (z - cam[2]) * (z - cam[2])) / R, time = mode === 'agent' ? 0.55 : fly ? 1.3 : 1.05, s = dt / 1000;
    glide(0, x, time, s); glide(1, y, time, s); glide(2, z, time, s);
    // up close at the note; a little further out while it is still far, so the way there can be seen
    glide(3, !on ? 3.1 : mode === 'agent' ? 0.8 + Math.min(way * 0.6, 0.7) : fly ? 0.75 : 0.55 + Math.min(way * 0.8, 1), time * 0.8, s);
    glide(4, on ? 0 : 1, time, s); glide(5, mode === 'wander' && on && !fly ? 1 : 0, 0.7, s); glide(6, fly ? 0.38 : 0, 1.4, s);
    moving = Math.abs(vel[0]) + Math.abs(vel[1]) + Math.abs(vel[2]) > R * 0.01 || Math.abs(vel[3]) > 0.01 || cam[5] > 0.05;
    var el = document.getElementById('btn'); if (el.on !== WANDER) { el.on = WANDER; el.className = WANDER ? 'on' : ''; el.textContent = WANDER ? '❚❚ Wander' : '▶ Wander'; }
  }
  var turn = 0, beat = -1, asked = false, cardEl = document.getElementById('card'), shownCard = 0;
  function card() { cardEl.children[0].textContent = stop.name; cardEl.children[1].textContent = stop.text; }
  // the note Wander stopped at: its links, its neighbours' names and its own name beside it
  function spot(lens, u) {
    if (!stop) return;
    var i = stop.i, x = S[i * 3], y = S[i * 3 + 1], c = PAL[G[i] % PAL.length], j, m = 0;
    if (S[i * 3 + 2]) {
      g.strokeStyle = c; g.lineWidth = 1.1 * u; g.globalAlpha = 0.4 * lens; g.beginPath();
      for (j in lit) { if (+j !== i) { g.moveTo(x, y); g.lineTo(S[j * 3], S[j * 3 + 1]); if (++m > 60) break; } }
      g.stroke();
      var s = 34 * u, bd = BODY && BODY[i]; if (!bd) { g.globalAlpha = 0.85 * lens; g.drawImage(sprite(c, 1), x - s, y - s, s * 2, s * 2); }
      else if (!bd.sun) { g.globalAlpha = 0.8 * lens; g.strokeStyle = '#dfe8ff'; g.lineWidth = 1.2; g.beginPath(); g.arc(x, y, bd.at * (bd.ring ? 2.6 : 1.7), 0, 6.2832); g.stroke(); }
      g.globalCompositeOperation = 'source-over'; g.font = '12px Roboto, system-ui, sans-serif'; g.fillStyle = '#c3cee2'; g.globalAlpha = 0.75 * lens;
      stop.names.forEach(function (n) { var a = n[0] * 3; if (S[a + 2] && (Math.abs(S[a] - x) > 40 || Math.abs(S[a + 1] - y) > 34)) g.fillText(n[1], S[a] + 9, S[a + 1] + 4); });
      g.globalCompositeOperation = 'lighter'; g.globalAlpha = 1;
    }
    var left = x > W * 0.62, off = Math.max(26, BODY && BODY[i] ? BODY[i].at * (BODY[i].sun ? 1.5 : BODY[i].ring ? 2.6 : 1.7) + 10 : 0);
    var cw = cardEl.offsetWidth, cx = left ? x - off - cw : x + off, cy = y - 20;
    if (cx < 6 || cx + cw > W - 6) { cx = Math.max(6, Math.min(W - 6 - cw, x - cw / 2)); cy = y + off; }   // no room beside the note: under it
    cardEl.style.transform = 'translate(' + Math.round(cx) + 'px,' + Math.round(Math.max(6, Math.min(H - 60, cy))) + 'px)';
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
  function wake() {
    if (raf || document.hidden) return;
    var busy = pulses.length || (moving && mode === 'agent') || performance.now() - touched < 2500;
    busyRun = !!busy;
    if (busy) { clearTimeout(timer); timer = 0; raf = requestAnimationFrame(draw); }
    else if (!timer) timer = setTimeout(function () { timer = 0; if (!raf) raf = requestAnimationFrame(draw); }, moving ? 28 : 55);   // calm: about 15 frames a second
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
  size(); wake();
  phonebox.on('push', function (all) {
    var a = all && all['mindscape-graph'], b = all && all['mindscape-pulse'], c = all && all['mindscape-tour'];
    if (a) graph(a.data);
    if (c && c.data && c.data.s && (!tour || c.at !== tourAt)) { tour = c.data; tourAt = c.at; NEW = {}; fresh(); }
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

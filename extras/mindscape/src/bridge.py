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

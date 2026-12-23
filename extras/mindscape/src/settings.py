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

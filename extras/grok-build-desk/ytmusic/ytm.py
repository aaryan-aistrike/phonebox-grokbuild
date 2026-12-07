#!/usr/bin/env python3
"""PhoneBox YouTube Music helper.

  ytm.py refresh   fetch Top songs / For you / New releases with ytmusicapi and push them to PhoneBox
  ytm.py play N    play item N of the last refresh in the YouTube Music tab in Chrome
  ytm.py status    one line for the PhoneBox tile

Reads the sign-in file browser.json next to this script (made by you with `ytmusicapi browser`).
Never prints or sends the sign-in itself; only song titles, artists, cover URLs and video/playlist ids go to PhoneBox.
"""
import json, os, subprocess, sys, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
AUTH = os.path.join(HERE, "browser.json")
CACHE = os.path.join(HERE, "lists.json")
STATUS = os.path.join(HERE, "status.txt")
PUSH = "http://127.0.0.1:8765/api/push/ytmusic"
MAX = 30


def thumb(x):
    t = x.get("thumbnails") or []
    if not t:
        return None
    best = sorted(t, key=lambda i: i.get("width", 0))
    pick = next((i for i in best if i.get("width", 0) >= 120), best[-1])
    return pick.get("url")


def artists(x):
    a = x.get("artists") or []
    if isinstance(a, list):
        return ", ".join(i["name"] for i in a if isinstance(i, dict) and i.get("name") and not i["name"].endswith((" views", " plays")))
    return x.get("author") or x.get("year") or ""


def item(x, kind=None):
    vid, pl, br = x.get("videoId"), x.get("playlistId") or x.get("audioPlaylistId"), x.get("browseId")
    if not (vid or pl or br):
        return None
    return {"t": x.get("title") or "?", "a": artists(x) or x.get("description", "")[:60],
            "img": thumb(x), "v": vid, "p": pl, "b": br, "k": kind or ("song" if vid else "list")}


def refresh():
    from ytmusicapi import YTMusic
    yt = YTMusic(AUTH)
    home = yt.get_home(limit=8)
    shelves = {s.get("title", ""): s.get("contents") or [] for s in home}

    # Top songs: YouTube Music's own Replay Mix (songs you play most); else most played in recent history
    top, top_label = [], "Top songs"
    replay = None
    for title, contents in shelves.items():
        for c in contents:
            if isinstance(c, dict) and "replay mix" in (c.get("title") or "").lower() and c.get("playlistId"):
                replay = c["playlistId"]
                break
        if replay:
            break
    if replay:
        try:
            top = [item(t, "song") for t in yt.get_playlist(replay, limit=MAX).get("tracks", [])]
            top_label = "Top songs · Replay Mix"
        except Exception:
            top = []
    if not top:
        counts, first = {}, {}
        for h in yt.get_history():
            v = h.get("videoId")
            if v:
                counts[v] = counts.get(v, 0) + 1
                first.setdefault(v, h)
        ranked = sorted(counts, key=lambda v: -counts[v])
        top = [item(first[v], "song") for v in ranked]
        top_label = "Most played recently"

    # For you: Quick picks first, then the other recommendation shelves (mixes, listen again)
    rec = []
    order = sorted(shelves, key=lambda t: (0 if "quick picks" in t.lower() else 1 if "mixed for you" in t.lower() else 2))
    for title in order:
        if "new release" in title.lower():
            continue
        for c in shelves[title]:
            if isinstance(c, dict):
                it = item(c)
                if it:
                    it["s"] = title
                    rec.append(it)

    # New releases: the home shelf if there is one, else the Explore page
    new = []
    for title, contents in shelves.items():
        if "new release" in title.lower():
            new = [item(c) for c in contents if isinstance(c, dict)]
    if not new:
        try:
            ex = yt.get_explore()
            nr = ex.get("new_releases") or []
            if isinstance(nr, dict):
                nr = nr.get("items", [])
            new = [item(c, "album") for c in nr if isinstance(c, dict)]
        except Exception:
            new = []

    lists = {"top": [i for i in top if i][:MAX], "rec": [i for i in rec if i][:MAX], "new": [i for i in new if i][:MAX]}
    flat, out = [], {"updated": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "topLabel": top_label, "lists": {}}
    for key, rows in lists.items():
        out["lists"][key] = []
        for r in rows:
            r = dict(r, i=len(flat))
            flat.append(r)
            out["lists"][key].append({k: r[k] for k in ("i", "t", "a", "img", "k") if r.get(k) is not None} | ({"s": r["s"]} if r.get("s") else {}))
    with open(CACHE, "w") as f:
        json.dump(flat, f)
    body = json.dumps(out).encode()
    req = urllib.request.Request(PUSH, data=body, method="POST", headers={"Content-Type": "application/json"})
    urllib.request.urlopen(req, timeout=5).read()
    return f"{len(lists['top'])} top · {len(lists['rec'])} for you · {len(lists['new'])} new"


def chrome_open(url):
    script = f'''
set u to "{url}"
tell application "Google Chrome"
  set done to false
  repeat with w in windows
    repeat with t in tabs of w
      if URL of t contains "music.youtube.com" then
        set URL of t to u
        set done to true
        exit repeat
      end if
    end repeat
    if done then exit repeat
  end repeat
  if not done then open location u
end tell'''
    subprocess.run(["/usr/bin/osascript", "-e", script], check=True, timeout=10)


def play(n):
    flat = json.load(open(CACHE))
    r = flat[int(float(n))]
    if r.get("v"):
        url = f"https://music.youtube.com/watch?v={r['v']}" + (f"&list={r['p']}" if r.get("p") else "")
    elif r.get("p"):
        url = f"https://music.youtube.com/watch?list={r['p']}"
    else:
        url = f"https://music.youtube.com/browse/{r['b']}"
    chrome_open(url)


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "status"
    if cmd == "play":
        play(sys.argv[2])
    elif cmd == "refresh":
        try:
            msg = "YouTube Music · " + refresh() + " · " + time.strftime("%H:%M")
        except Exception as ex:
            msg = "YouTube Music refresh failed: " + type(ex).__name__ + " " + str(ex)[:120]
        open(STATUS, "w").write(msg)
        print(msg)
    else:
        print(open(STATUS).read() if os.path.exists(STATUS) else "YouTube Music · waiting for first refresh")

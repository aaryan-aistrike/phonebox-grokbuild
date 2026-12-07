d="$HOME/Library/Caches/PhoneBoxCursor"; mkdir -p "$d"; c="$d/cost365.json"
if [ ! -s "$c" ] || [ -n "$(find "$c" -mmin +360 2>/dev/null)" ]; then
  if ! pgrep -qf "codexbar cost --provider cursor --days 365"; then
    nohup sh -c '/opt/homebrew/bin/codexbar cost --provider cursor --days 365 --format json > "$0.tmp" 2>"$0.err" && mv "$0.tmp" "$0"' "$c" >/dev/null 2>&1 &!
  fi
fi
json=$(/usr/bin/python3 - "$c" <<'PY'
import json, sys, os, subprocess, datetime as dt, calendar as cal
cache = sys.argv[1]
out = {"updated": dt.datetime.now().astimezone().isoformat()}
try:
    r = subprocess.run(["/opt/homebrew/bin/codexbar", "usage", "--provider", "cursor", "--format", "json"],
                       capture_output=True, text=True, timeout=14)
    u = json.loads(r.stdout)[0]["usage"]["providerCost"]
    e = dt.datetime.fromisoformat(u["resetsAt"].replace("Z", "+00:00")).astimezone()
    y, m = (e.year, e.month - 1) if e.month > 1 else (e.year - 1, 12)
    s = e.replace(year=y, month=m, day=min(e.day, cal.monthrange(y, m)[1]))
    out["cycle"] = {"used": u["used"], "start": s.date().isoformat(), "end": e.date().isoformat()}
except Exception as ex:
    out["cycleError"] = str(ex)[:120]
if os.path.exists(cache) and os.path.getsize(cache) > 0:
    d = json.load(open(cache))[0]
    dl = d.get("daily", [])
    months = {}
    for x in dl:
        k = x["date"][:7]
        months[k] = months.get(k, 0) + (x.get("totalCost") or 0)
    out["months"] = [{"m": k, "v": round(v, 2)} for k, v in sorted(months.items())]
    out["total"] = {"metered": round(d.get("meteredCostUSD") or 0, 2),
                    "est": round((d.get("totals") or {}).get("totalCost") or 0, 2),
                    "since": dl[0]["date"] if dl else None}
print(json.dumps(out))
PY
)
printf '%s' "$json" | curl -s -m 5 -X POST -H 'Content-Type: application/json' --data-binary @- \
  http://127.0.0.1:8765/api/push/cursor-spend >/dev/null \
  && echo "Cursor spend data · sent $(date +%H:%M)" || echo "could not send Cursor spend data"

# --- daily tokens / cost for the Work page (last 30 days, refreshed every 4 min in the background) ---
c30="$d/cost30.json"
if [ ! -s "$c30" ] || [ -n "$(find "$c30" -mmin +4 2>/dev/null)" ]; then
  if ! pgrep -qf "codexbar cost --provider cursor --days 30"; then
    nohup sh -c '/opt/homebrew/bin/codexbar cost --provider cursor --days 30 --format json > "$0.tmp" 2>"$0.err" && mv "$0.tmp" "$0"' "$c30" >/dev/null 2>&1 &!
  fi
fi
if [ -s "$c30" ]; then
  /usr/bin/python3 - "$c30" <<'PY' | curl -s -m 5 -X POST -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:8765/api/push/cursor-usage >/dev/null
import json, sys, os, datetime as dt
d = json.load(open(sys.argv[1]))[0]
days = {x["date"]: x for x in d.get("daily", [])}
today = dt.date.today()
out = {"updated": dt.datetime.fromtimestamp(os.path.getmtime(sys.argv[1])).astimezone().isoformat(), "days": []}
for i in range(13, -1, -1):
    k = (today - dt.timedelta(days=i)).isoformat()
    x = days.get(k, {})
    out["days"].append({"d": k, "tok": x.get("totalTokens") or 0, "cost": round(x.get("totalCost") or 0, 2)})
t = days.get(today.isoformat(), {})
models = sorted(t.get("modelBreakdowns") or [], key=lambda m: -(m.get("totalTokens") or 0))
out["today"] = {"tok": t.get("totalTokens") or 0, "cost": round(t.get("totalCost") or 0, 2),
                "in": t.get("inputTokens") or 0, "out": t.get("outputTokens") or 0, "cache": t.get("cacheReadTokens") or 0,
                "models": [{"n": m.get("modelName"), "tok": m.get("totalTokens") or 0} for m in models[:3]]}
out["last30"] = {"tok": d.get("last30DaysTokens") or 0, "cost": round(d.get("last30DaysCostUSD") or 0, 2)}
print(json.dumps(out))
PY
fi

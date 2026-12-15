# Kuma (VPS_PROD, 2.x) socket API helper — runs INSIDE a throwaway python container on the VPS that shares
# uptime-kuma's network namespace (see kuma-api.sh). Auth: KUMA_JWT env (portfolio .env.prod KUMA_2_JWT_TOKEN; the
# account has 2FA, so login_by_token only). uptime-kuma-api 1.2.1 was written for Kuma 1.x:
#   - Kuma 2.x has monitor.conditions NOT NULL → add_monitor() fails; build the payload and send it with conditions="[]".
#   - api.get_monitors() right after an add can return a cached list without the new monitor: re-login to re-read.
# usage: kuma_api.py list
#        kuma_api.py add-http NAME URL CODES [INTERVAL] [like=<monitor id to copy interval/retries/timeout from>]
#        kuma_api.py pause|resume ID
import json, os, sys
from uptime_kuma_api import UptimeKumaApi, MonitorType

def connect():
    api = UptimeKumaApi("http://127.0.0.1:3001", timeout=30)
    api.login_by_token(os.environ["KUMA_JWT"])
    return api

a = sys.argv[1:]
api = connect()
if not a or a[0] == "list":
    for m in sorted(api.get_monitors(), key=lambda m: m["id"]):
        print(m["id"], "on " if m["active"] else "off", m["type"], m["name"], "|", m.get("url") or m.get("hostname") or "")
elif a[0] == "add-http":
    name, url, codes = a[1], a[2], [c.strip() for c in a[3].split(",")]
    opts = dict(x.split("=", 1) for x in a[4:] if "=" in x)
    plain = [x for x in a[4:] if "=" not in x]
    ref = next((m for m in api.get_monitors() if str(m["id"]) == opts.get("like")), None) if "like" in opts else None
    if any(m["name"] == name for m in api.get_monitors()):
        sys.exit(f"monitor named {name!r} already exists")
    data = api._build_monitor_data(
        type=MonitorType.HTTP, name=name, url=url, method="GET",
        interval=int(plain[0]) if plain else (ref["interval"] if ref else 300),
        retryInterval=ref["retryInterval"] if ref else 300,
        maxretries=ref["maxretries"] if ref else 1,
        timeout=ref.get("timeout", 48) if ref else 48,
        accepted_statuscodes=codes, maxredirects=0,
        description=opts.get("description", ""),
    )
    data["conditions"] = "[]"
    print("added:", json.dumps(api._call("add", data)))
elif a[0] in ("pause", "resume"):
    print(json.dumps((api.pause_monitor if a[0] == "pause" else api.resume_monitor)(int(a[1]))))
else:
    sys.exit(__doc__ or "see header")
api.disconnect()

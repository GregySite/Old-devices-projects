#!/usr/bin/env python3
"""iPad dashboard server.

Serves www/ over plain HTTP (iOS 9 Safari) and exposes a few JSON endpoints:
  /api/config   : city, lists, what is enabled
  /api/weather  : Open-Meteo relay (no HTTPS/CORS on the iPad side)
  /api/news     : headlines of the RSS feeds in config.json
  /api/keep     : Google Keep shopping list (when configured)
  /api/tuya     : Tuya devices and their state (when configured)
  POST /api/keep/toggle, /api/keep/add, /api/tuya/toggle
"""
import json, os, subprocess, sys, threading, time, urllib.request, urllib.parse
import xml.etree.ElementTree as ET
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
WWW = os.path.join(HERE, "www")
CONFIG = json.load(open(os.path.join(HERE, "config.json"), encoding="utf-8"))
CACHE = {}
LOCK = threading.Lock()


def cached(key, ttl, fn):
    now = time.time()
    with LOCK:
        hit = CACHE.get(key)
        if hit and hit[0] > now:
            return hit[1]
    data = fn()
    with LOCK:
        CACHE[key] = (now + ttl, data)
    return data


def http_get(url, timeout=15):
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0 ipad-dashboard"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


# ---------- weather ----------
def weather():
    url = ("https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s"
           "&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,is_day"
           "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"
           "&forecast_days=6&timezone=auto" % (CONFIG["lat"], CONFIG["lon"]))
    return json.loads(http_get(url).decode("utf-8"))


# ---------- news ----------
def news():
    items = []
    for url in CONFIG.get("rss", []):
        try:
            root = ET.fromstring(http_get(url))
            source = (root.findtext("channel/title") or url).strip().split(" - ")[0].split(" : ")[0]
            for it in root.iter("item"):
                title = (it.findtext("title") or "").strip()
                if title:
                    items.append({"source": source, "title": title})
                if sum(1 for i in items if i["source"] == source) >= 8:
                    break
        except Exception as e:  # noqa
            items.append({"source": "error", "title": "%s : %s" % (url, e)})
    return {"items": items}


# ---------- Google Keep (optional) ----------
_keep = None


def keep_client():
    global _keep
    if _keep is None:
        import gkeepapi  # installed only if keep.enabled
        k = gkeepapi.Keep()
        k.resume(CONFIG["keep"]["email"], CONFIG["keep"]["master_token"], device_id=CONFIG["keep"].get("device_id"))
        _keep = k
    return _keep


def keep_note():
    k = keep_client()
    k.sync()
    for n in k.find(func=lambda n: n.title.strip().lower() == CONFIG["keep"]["note_title"].lower() and not n.trashed):
        return n
    return None


def keep_list():
    if not CONFIG["keep"].get("enabled"):
        return {"configured": False, "items": []}
    n = keep_note()
    if n is None:
        return {"configured": True, "error": "note not found: %s" % CONFIG["keep"]["note_title"], "items": []}
    items = [{"id": i.id, "text": i.text, "checked": bool(i.checked)} for i in n.items]
    items.sort(key=lambda i: i["checked"])
    return {"configured": True, "title": n.title, "items": items}


def keep_toggle(item_id):
    n = keep_note()
    for i in n.items:
        if i.id == item_id:
            i.checked = not i.checked
    keep_client().sync()
    return keep_list()


def keep_add(text):
    n = keep_note()
    n.add(text, False)
    keep_client().sync()
    return keep_list()


# ---------- Tuya (optional) ----------
def tuya_device(cfg):
    import tinytuya  # installed only if tuya.enabled
    d = tinytuya.OutletDevice(cfg["id"], cfg["ip"], cfg["key"])
    d.set_version(float(cfg.get("version", 3.3)))
    d.set_socketTimeout(3)
    return d


def tuya_list():
    if not CONFIG["tuya"].get("enabled"):
        return {"configured": False, "devices": []}
    out = []
    for cfg in CONFIG["tuya"]["devices"]:
        entry = {"id": cfg["id"], "name": cfg["name"], "on": None}
        try:
            st = tuya_device(cfg).status()
            dps = st.get("dps", {})
            entry["on"] = bool(dps.get(str(cfg.get("dp", 1))))
        except Exception as e:  # noqa
            entry["error"] = str(e)
        out.append(entry)
    return {"configured": True, "devices": out}


def tuya_toggle(dev_id):
    for cfg in CONFIG["tuya"]["devices"]:
        if cfg["id"] == dev_id:
            d = tuya_device(cfg)
            dp = str(cfg.get("dp", 1))
            cur = bool(d.status().get("dps", {}).get(dp))
            d.set_value(int(dp), not cur)
    with LOCK:
        CACHE.pop("tuya", None)
    return tuya_list()


# ---------- HTTP ----------
class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=WWW, **kw)

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    def send_json(self, obj, status=200):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def end_headers(self):
        if not self.path.startswith("/api/"):
            self.send_header("Cache-Control", "no-cache")
        super().end_headers()

    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        try:
            if path == "/api/config":
                return self.send_json({"city": CONFIG["city"], "keep": bool(CONFIG["keep"].get("enabled")),
                                       "tuya": bool(CONFIG["tuya"].get("enabled")), "now": int(time.time() * 1000)})
            if path == "/api/weather":
                return self.send_json(cached("weather", 900, weather))
            if path == "/api/news":
                return self.send_json(cached("news", 600, news))
            if path == "/api/keep":
                return self.send_json(cached("keep", 60, keep_list))
            if path == "/api/tuya":
                return self.send_json(cached("tuya", 10, tuya_list))
        except Exception as e:  # noqa
            return self.send_json({"error": str(e)}, 502)
        return super().do_GET()

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        length = int(self.headers.get("Content-Length") or 0)
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
            if path == "/api/keep/toggle":
                res = keep_toggle(body["id"])
            elif path == "/api/keep/add":
                res = keep_add(body["text"].strip())
            elif path == "/api/tuya/toggle":
                res = tuya_toggle(body["id"])
            else:
                return self.send_json({"error": "not found"}, 404)
            with LOCK:
                CACHE.pop("keep", None)
            return self.send_json(res)
        except Exception as e:  # noqa
            return self.send_json({"error": str(e)}, 502)


if __name__ == "__main__":
    port = int(os.environ.get("PORT", CONFIG.get("port", 8080)))
    srv = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    host = subprocess.run(["scutil", "--get", "LocalHostName"], capture_output=True, text=True).stdout.strip()
    ip = subprocess.run(["ipconfig", "getifaddr", "en0"], capture_output=True, text=True).stdout.strip()
    print("Dashboard: http://%s.local:%d/  or  http://%s:%d/" % (host, port, ip, port), flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass

#!/usr/bin/env python3
"""Connects the dashboard to Google Keep (personal Gmail account).

Run it yourself in the Terminal:  .venv/bin/python keep_setup.py
The long-lived key is written to config.json as soon as it is obtained, before anything else.
Notes are listed directly through the Keep API (without gkeepapi, too old for recent notes).
"""
import json, os, random, secrets, sys, time, warnings, webbrowser
warnings.filterwarnings("ignore")
import gpsoauth, requests

HERE = os.path.dirname(os.path.abspath(__file__))
CFG_PATH = os.path.join(HERE, "config.json")
cfg = json.load(open(CFG_PATH, encoding="utf-8"))
SCOPES = "oauth2:https://www.googleapis.com/auth/memento https://www.googleapis.com/auth/reminders"


def save():
    json.dump(cfg, open(CFG_PATH, "w", encoding="utf-8"), indent=2, ensure_ascii=False)
    os.chmod(CFG_PATH, 0o600)


def tz(t=None):
    t = time.time() if t is None else t
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + ".%06dZ" % int((t % 1) * 1e6)


def keep_changes(auth, target=None):
    """One call to the Keep API: returns the raw JSON (nodes, toVersion, truncated)."""
    body = {
        "nodes": [], "clientTimestamp": tz(),
        "requestHeader": {
            "clientSessionId": "s--%d--%d" % (int(time.time() * 1000), random.randint(1000000000, 9999999999)),
            "clientPlatform": "ANDROID",
            "clientVersion": {"major": "9", "minor": "9", "build": "9", "revision": "9"},
            "capabilities": [{"type": t} for t in ("NC", "PI", "LB", "AN", "SH", "DR", "TR", "IN", "SNB", "MI", "CO")],
        },
    }
    if target:
        body["targetVersion"] = target
    r = requests.post("https://www.googleapis.com/notes/v1/changes", json=body, timeout=60,
                      headers={"Authorization": "OAuth " + auth, "User-Agent": "x-gkeepapi/0.14.2 (https://github.com/kiwiz/gkeepapi)"})
    return r.json()


k = cfg.setdefault("keep", {})
if k.get("master_token"):
    print("A Keep key already exists in config.json (account %s)." % k.get("email"))
    if input("Replace it? [y/N] ").strip().lower() != "y":
        sys.exit(0)

print("""
=== Step 1: get an OAuth token in your browser ===
  1. The page https://accounts.google.com/EmbeddedSetup will open (reload it if it was already open).
  2. Sign in with the Gmail account that shares the shopping note.
  3. When the page spins forever or shows "Google Services": Cmd+Alt+I in Chrome,
     Application tab > Cookies > accounts.google.com, filter "oauth_token".
  4. Copy the value (it starts with oauth2_4/). It can only be used once: if an attempt
     fails, reload the page and copy it again.
""")
input("Press Enter to open the page... ")
webbrowser.open("https://accounts.google.com/EmbeddedSetup")

email = input("\nGmail address: ").strip()
oauth = input("Value of the oauth_token cookie: ").strip()
android_id = secrets.token_hex(8)

print("\nExchanging the token...")
res = gpsoauth.exchange_token(email, oauth, android_id)
master = res.get("Token")
if not master:
    print("Failed:", res.get("Error"), res.get("ErrorDetail", ""))
    sys.exit(1)

k.update({"enabled": True, "email": email, "master_token": master, "device_id": android_id})
k.setdefault("note_title", "Shopping")
save()
print("Long-lived key obtained and saved in config.json.")

print("Connecting to Keep...")
oa = gpsoauth.perform_oauth(email, master, android_id, service=SCOPES, app="com.google.android.keep",
                            client_sig="38918a453d07199354f8b19af05ec6562ced5788")
auth = oa.get("Auth")
if not auth:
    print("OAuth token refused:", oa.get("Error"), "- the key is saved anyway, the note title stays", k["note_title"])
    sys.exit(1)

nodes, version = {}, None
while True:
    ch = keep_changes(auth, version)
    if "error" in ch:
        print("Keep error:", ch["error"])
        sys.exit(1)
    for n in ch.get("nodes", []):
        if "parentId" in n:
            nodes[n["id"]] = n
        else:
            nodes.pop(n["id"], None)
    version = ch.get("toVersion")
    if not ch.get("truncated"):
        break


def epoch(s):
    return (not s) or s.startswith("1970-01-01T00:00:00")


lists = [n for n in nodes.values() if n.get("type") == "LIST" and epoch(n.get("timestamps", {}).get("trashed")) and epoch(n.get("timestamps", {}).get("deleted"))]
lists.sort(key=lambda n: n.get("timestamps", {}).get("updated", ""), reverse=True)
print("\n=== Step 2: choose the note ===")
for i, n in enumerate(lists, 1):
    items = [x for x in nodes.values() if x.get("type") == "LIST_ITEM" and x.get("parentId") == n["id"] and epoch(x.get("timestamps", {}).get("deleted"))]
    print("  %2d. %s  (%d items)" % (i, n.get("title") or "(untitled)", len(items)))
choice = input("Number of the shopping list [%s]: " % k["note_title"]).strip()
if choice:
    k["note_title"] = lists[int(choice) - 1].get("title") or k["note_title"]
    save()
print("\nOK: Keep is set to the note \"%s\"." % k["note_title"])

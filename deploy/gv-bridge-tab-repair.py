#!/usr/bin/env python3
"""Replace an unresponsive Google Voice page in the GV bridge Chrome (CDP on :9224).

Called by refresh-gv-cookies.sh after the mute step has found the GV page unresponsive
(or missing) several ticks in a row. Installed to /opt/rotary-phone/ by
install-gv-cookie-refresh.sh; this file in deploy/ is the canonical copy.

WHY THIS EXISTS. On 2026-12-02 ~09:20 the bridge's GV page stopped running: the tab
stayed listed and browser-level CDP answered, but its renderer (31 MB, ~4 s of CPU in
4 days) never answered Runtime.evaluate again, for 30+ hours, and nothing noticed
because the watchdog only checks that a Chrome process exists. Repaired by hand on
2026-12-03 exactly as below: a fresh background tab got a new renderer, loaded
signed in, and the stuck tab was closed (docs/KNOWN-ISSUES.md).

WHAT IT DOES, in this order (opening first, so the cookie extractor never finds no tab):
  1. Target.createTarget voice.google.com, background:true. Never activateTarget:
     closing the old tab is what selects the new one, and nothing raises the window
     over Radio Console's kiosk.
  2. Poll the new tab until location is voice.google.com AND readyState is complete.
     ⚠ A new tab answers "complete about:blank" before it has navigated at all; the
     hand repair's first check accepted exactly that. The URL is the check.
  3. Close every OTHER voice.google.com page, then confirm the new one still answers.

Exit 0 = replaced and verified.
Exit 3 = the new tab did not come up either; it was closed, old pages untouched.
         The caller restarts Chrome (the renderer problem is browser-wide).
Exit 4 = the new tab landed on a Google sign-in page; it was closed, old pages
         untouched. A restart cannot fix a sign-out; the session alarm owns that.
Exit 1 = CDP unreachable or any other error.

Env overrides (deploy/tests/repro-gv-tab-repair.sh):
  GV_TAB_REPAIR_CDP_URL   default http://localhost:9224
  GV_TAB_REPAIR_GV_URL    default https://voice.google.com/u/0/calls
  GV_TAB_REPAIR_LOAD_SECS default 45   (how long the new tab gets to load)
  GV_TAB_REPAIR_POLL_SECS default 2
  GV_TAB_REPAIR_STEP      default 5    (per network step)
"""
import asyncio
import json
import os
import sys
import time
import urllib.request
from urllib.parse import urlparse

import websockets

CDP_URL = os.environ.get("GV_TAB_REPAIR_CDP_URL", "http://localhost:9224").rstrip("/")
GV_URL = os.environ.get("GV_TAB_REPAIR_GV_URL", "https://voice.google.com/u/0/calls")
LOAD = float(os.environ.get("GV_TAB_REPAIR_LOAD_SECS", "45"))
POLL = float(os.environ.get("GV_TAB_REPAIR_POLL_SECS", "2"))
STEP = float(os.environ.get("GV_TAB_REPAIR_STEP", "5"))
PROBE = "document.readyState+' '+location.href"


def log(msg):
    print(f"gv-bridge-tab-repair: {msg}", file=sys.stderr)


def get_json(path):
    with urllib.request.urlopen(CDP_URL + path, timeout=STEP) as r:
        return json.loads(r.read())


BROWSER_WS = None   # set in main(); its host:port is where Chrome serves page sockets


def page_ws(target_id):
    return f"ws://{urlparse(BROWSER_WS).netloc}/devtools/page/{target_id}"


async def call(ws_url, method, params=None):
    async with websockets.connect(ws_url, open_timeout=STEP, close_timeout=1,
                                  max_size=10_000_000) as ws:
        await ws.send(json.dumps({"id": 1, "method": method, "params": params or {}}))
        while True:
            msg = json.loads(await asyncio.wait_for(ws.recv(), STEP))
            if msg.get("id") == 1:
                if "error" in msg:
                    raise RuntimeError(f"{method}: {msg['error']}")
                return msg.get("result", {})


async def probe(target_id):
    """'complete https://...' from the page, or None if it does not answer."""
    try:
        r = await call(page_ws(target_id), "Runtime.evaluate",
                       {"expression": PROBE, "returnByValue": True})
        return r.get("result", {}).get("value")
    except Exception:
        return None


def is_gv(value):
    if not value or not value.startswith("complete "):
        return False
    return urlparse(value.split(" ", 1)[1]).netloc == "voice.google.com"


def is_signin(value):
    return bool(value) and "accounts.google.com" in value


def gv_pages():
    return [t["id"] for t in get_json("/json")
            if t.get("type") == "page" and "voice.google.com" in t.get("url", "")]


async def main():
    global BROWSER_WS
    browser = BROWSER_WS = get_json("/json/version")["webSocketDebuggerUrl"]
    old = gv_pages()
    log(f"GV pages before: {len(old)}")

    new = (await call(browser, "Target.createTarget",
                      {"url": GV_URL, "background": True}))["targetId"]
    log(f"opened {new[:8]}")

    deadline = time.monotonic() + LOAD
    value = None
    while time.monotonic() < deadline:
        value = await probe(new)
        if is_gv(value) or is_signin(value):
            break
        await asyncio.sleep(POLL)

    if not is_gv(value):
        await call(browser, "Target.closeTarget", {"targetId": new})
        if is_signin(value):
            log(f"new tab landed on sign-in ({value}); closed it, old pages kept")
            return 4
        log(f"new tab did not load GV within {LOAD:g}s (last: {value}); closed it, old pages kept")
        return 3

    for t in old:
        if t != new:
            await call(browser, "Target.closeTarget", {"targetId": t})
    await asyncio.sleep(1)
    after = await probe(new)
    if not is_gv(after):
        log(f"replaced, but the new tab stopped answering after the swap (last: {after})")
        return 3
    log(f"replaced {len(old)} page(s) with {new[:8]}: {after}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(asyncio.run(asyncio.wait_for(main(), LOAD + 30)))
    except Exception as e:
        log(f"{type(e).__name__}: {e}")
        sys.exit(1)

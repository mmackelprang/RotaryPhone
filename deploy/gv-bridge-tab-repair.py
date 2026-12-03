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
  1. Target.createTarget voice.google.com, background:true. Never activateTarget, so
     nothing raises the bridge window over Radio Console's kiosk. (Which tab Chrome
     selects after the old one closes is Chrome's tab-strip policy; either way the
     window is not raised. Nothing here depends on the new tab being the active one.)
  2. Poll the new tab's LIVE location until it is voice.google.com AND complete.
     ⚠ A new tab answers "complete about:blank" before it has navigated at all; the
     hand repair's first check accepted exactly that. The URL is the check.
  3. Close every OTHER voice.google.com page, then confirm the new one still answers.
  On every failing path the new tab is closed again (finally), so a failed repair never
  leaves two GV pages for gv-auto-relogin to trip over.

EXIT CODES, and why only ONE of them may lead to a Chrome restart:
  0  replaced and verified.
  3  the new tab NEVER ANSWERED a single probe (or the swapped-in tab stopped answering
     after the old pages were closed). That means renderers are not starting, which is
     browser-wide, so the caller restarts Chrome. Old pages untouched in the first case.
  4  the new tab answered from a SIGNED-OUT page: accounts.google.com, or the Workspace
     Voice landing page a signed-out voice.google.com URL is redirected to (the same
     parsed-host rule as GVApiAdapter.IsSignedOutPage and gv-auto-relogin.sh tier 2).
     A restart cannot fix a sign-out, and would kill an auto-relogin in flight.
  5  the new tab answered, but from somewhere else: never left about:blank, a
     chrome-error page (box offline, DNS), Google's /sorry page, or a CDP error reply.
     The renderer works, so a restart would not help either. Logged, nothing restarted.
  1  CDP unreachable, or any other error.
(PR #112 review B1: the first version returned 3, and so restarted Chrome every 6 h, for
any page that was not voice.google.com, a signed-out session included.)

Env overrides (deploy/tests/repro-gv-tab-repair.sh):
  GV_TAB_REPAIR_CDP_URL   default http://localhost:9224
  GV_TAB_REPAIR_GV_URL    default https://voice.google.com/u/0/calls
  GV_TAB_REPAIR_LOAD_SECS default 45   (how long the new tab gets to load)
  GV_TAB_REPAIR_POLL_SECS default 2
  GV_TAB_REPAIR_STEP      default 5    (per network step)
  GV_TAB_REPAIR_VERIFY_TRIES default 3 (post-swap probes, POLL apart)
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
VERIFY_TRIES = int(os.environ.get("GV_TAB_REPAIR_VERIFY_TRIES", "3"))
PROBE = "document.readyState+' '+location.href"

EXIT_OK, EXIT_ERROR, EXIT_STUCK, EXIT_SIGNED_OUT, EXIT_UNEXPECTED = 0, 1, 3, 4, 5
BROWSER_WS = None   # set in main(); its host:port is where Chrome serves page sockets


def log(msg):
    print(f"gv-bridge-tab-repair: {msg}", file=sys.stderr)


def get_json(path):
    with urllib.request.urlopen(CDP_URL + path, timeout=STEP) as r:
        return json.loads(r.read())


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
    """(answered, value). answered is False only when the page gave NO answer at all
    (timeout, connection refused); a CDP error or a JS exception IS an answer."""
    try:
        r = await call(page_ws(target_id), "Runtime.evaluate",
                       {"expression": PROBE, "returnByValue": True})
    except RuntimeError as e:          # CDP error reply: the renderer is alive
        return True, f"error {e}"
    except Exception:
        return False, None
    if "exceptionDetails" in r:
        return True, "exception"
    return True, r.get("result", {}).get("value")


def split(value):
    """'complete https://host/path' -> (host, path), or None if not loaded."""
    if not isinstance(value, str) or not value.startswith("complete "):
        return None
    u = urlparse(value.split(" ", 1)[1])
    return (u.hostname or "").lower(), u.path or "/"


def is_gv(value):
    hp = split(value)
    return hp is not None and hp[0] == "voice.google.com"


def is_signed_out(value):
    hp = split(value)
    if hp is None:
        return False
    host, path = hp
    return host == "accounts.google.com" or (
        host == "workspace.google.com" and path.lower().startswith("/products/voice"))


def is_gv_page(t):
    try:
        return t.get("type") == "page" and urlparse(t.get("url", "")).hostname == "voice.google.com"
    except ValueError:
        return False


async def close(browser, target_id, why):
    try:
        await call(browser, "Target.closeTarget", {"targetId": target_id})
        return True
    except Exception as e:   # a vanished target must not change the diagnosis
        log(f"could not close {why} {target_id[:8]}: {type(e).__name__}: {e}")
        return False


async def main():
    global BROWSER_WS
    browser = BROWSER_WS = get_json("/json/version")["webSocketDebuggerUrl"]
    old = [t["id"] for t in get_json("/json") if is_gv_page(t)]
    log(f"GV pages before: {len(old)}")

    new = (await call(browser, "Target.createTarget",
                      {"url": GV_URL, "background": True}))["targetId"]
    log(f"opened {new[:8]}")
    keep_new = False
    try:
        deadline = time.monotonic() + LOAD
        answered, value = False, None
        while time.monotonic() < deadline:
            a, v = await probe(new)
            if a:
                answered, value = True, v
                if is_gv(v) or is_signed_out(v):
                    break
            await asyncio.sleep(POLL)

        if not is_gv(value):
            if is_signed_out(value):
                log(f"new tab landed on a signed-out page ({value}); closed it, old pages kept")
                return EXIT_SIGNED_OUT
            if answered:
                log(f"new tab answered but did not load GV within {LOAD:g}s (last: {value}); "
                    "closed it, old pages kept, NOT a browser-wide fault")
                return EXIT_UNEXPECTED
            log(f"new tab never answered in {LOAD:g}s; closed it, old pages kept")
            return EXIT_STUCK

        keep_new = True
        for t in old:
            if t != new:
                await close(browser, t, "old page")
        for i in range(VERIFY_TRIES):
            await asyncio.sleep(POLL if i else 1)
            a, after = await probe(new)
            if is_gv(after):
                log(f"replaced {len(old)} page(s) with {new[:8]}: {after}")
                return EXIT_OK
        log(f"swapped, but the new tab stopped answering ({VERIFY_TRIES} tries; last: {after}); "
            "the old pages are already closed")
        return EXIT_STUCK
    finally:
        if not keep_new:
            await close(browser, new, "new tab")


if __name__ == "__main__":
    try:
        sys.exit(asyncio.run(asyncio.wait_for(main(), LOAD + 45)))
    except Exception as e:
        log(f"{type(e).__name__}: {e}")
        sys.exit(EXIT_ERROR)

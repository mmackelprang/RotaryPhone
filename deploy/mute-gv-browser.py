#!/usr/bin/env python3
"""Mute every voice.google.com tab in the GV bridge Chrome (CDP on :9224).

Run every 20 minutes by refresh-gv-cookies.sh (cron, and rotary-phone-cookies.service).
Installed to /opt/rotary-phone/mute-gv-browser.py by install-gv-cookie-refresh.sh;
this file in deploy/ is the canonical copy.

EVERY WAIT IS BOUNDED, and that is the point of this file.
The box-only original awaited `ws.recv()` with no timeout. When the CDP target
accepted the websocket but never answered Runtime.evaluate (a busy or backgrounded
tab), the process blocked forever, and each cron tick added another copy:
88 of them and about 1 GB of swap on `radio`, measured 2026-12-03
(docs/prompts/2026-12-03-radioconsole-mute-gv-browser-process-leak.md).
Now:
  * the /json fetch has a socket timeout (it runs before the event loop, so
    asyncio cannot cancel it);
  * the websocket handshake has open_timeout and close has close_timeout;
  * each recv has a per-step timeout;
  * the whole async part sits under one overall wait_for.
The /json timeout is per socket operation, not a total, so the end-to-end bound is
the one refresh-gv-cookies.sh adds with `timeout`; this file's bounds exist so the
script normally exits on its own and says why.

Exit 0 = at least one GV tab acknowledged the mute.
Exit 3 = a GV page is listed but did not answer in time (the 2026-12-02 frozen page).
Exit 4 = Chrome answers but lists no voice.google.com page.
Exit 1 = anything else: CDP unreachable (Chrome down is the watchdog's job), or the
         page answered with an error.
The reason goes to stderr. refresh-gv-cookies.sh counts consecutive 3s and 4s and,
past a threshold, runs gv-bridge-tab-repair.py; the codes are that contract.
(The original swallowed every exception and exited 0, so "Browser muted" was logged
even when nothing was muted.)

Environment overrides exist for deploy/tests/repro-mute-gv-browser.sh:
  MUTE_GV_CDP_URL        default http://localhost:9224
  MUTE_GV_STEP_TIMEOUT   seconds per network step, default 5
  MUTE_GV_TOTAL_TIMEOUT  seconds for all tabs together, default 12
                         (5 for /json + 12 + 1 close + start-up stays under the
                         wrapper's 20 s hard limit, so the script reports its own reason)
"""
import asyncio
import json
import os
import sys
import urllib.request
from urllib.parse import urlparse

import websockets

CDP_URL = os.environ.get("MUTE_GV_CDP_URL", "http://localhost:9224").rstrip("/")
STEP = float(os.environ.get("MUTE_GV_STEP_TIMEOUT", "5"))
TOTAL = float(os.environ.get("MUTE_GV_TOTAL_TIMEOUT", "12"))

# ⚠ MUST BE IDEMPOTENT. It runs every 20 minutes into the same page, and
# Runtime.evaluate runs a classic script in the page's global scope, where a top-level
# `const` persists. The original declared `const O=window.Audio` at top level, so every
# run after the first in a page load was an early SyntaxError ("Identifier 'O' has
# already been declared") and nothing ran. Hence the IIFE, and the __gvMuted guard so
# the Audio/play wrappers are installed once instead of stacking.
MUTE_JS = """(()=>{
document.querySelectorAll("audio,video").forEach(e=>{e.muted=true;e.volume=0;e.pause()});
if(!window.__gvMuted){window.__gvMuted=1;
const O=window.Audio;window.Audio=function(...a){const x=new O(...a);x.muted=true;x.volume=0;return x};
window.Audio.prototype=O.prototype;
HTMLAudioElement.prototype.play=function(){this.muted=true;this.volume=0;return Promise.resolve()}}
return "ok"})()"""


async def mute_tab(ws_url):
    async with websockets.connect(
        ws_url, max_size=5_000_000, open_timeout=STEP, close_timeout=1
    ) as ws:
        await ws.send(json.dumps(
            {"id": 1, "method": "Runtime.evaluate", "params": {"expression": MUTE_JS}}))
        # Skip any CDP event frames that arrive first; the reply is the frame with id 1.
        # Each recv is bounded by STEP; an endless stream of events is bounded by TOTAL.
        while True:
            msg = json.loads(await asyncio.wait_for(ws.recv(), STEP))
            if msg.get("id") == 1:
                if "error" in msg or "exceptionDetails" in msg.get("result", {}):
                    raise RuntimeError(f"Runtime.evaluate failed: {msg}")
                return


EXIT_UNRESPONSIVE = 3
EXIT_NO_PAGE = 4


async def mute_all(targets, timeouts, muted):
    for t in targets:
        try:
            await mute_tab(t["webSocketDebuggerUrl"])
            muted.append(t)
        except Exception as e:  # one bad tab must not stop the others
            if isinstance(e, (asyncio.TimeoutError, TimeoutError)):  # distinct classes before 3.11
                timeouts.append(t)
            print(f"mute-gv-browser: {t.get('type')} {t.get('url', '')[:80]} "
                  f"({t['webSocketDebuggerUrl'].rsplit('/', 1)[-1]}): {type(e).__name__}: {e}",
                  file=sys.stderr)


def main():
    try:
        with urllib.request.urlopen(f"{CDP_URL}/json", timeout=STEP) as r:
            tabs = json.loads(r.read())
    except Exception as e:
        print(f"mute-gv-browser: CDP {CDP_URL}/json unreachable: {type(e).__name__}: {e}",
              file=sys.stderr)
        return 1

    # Pages only: a voice.google.com service worker or iframe target can also be listed,
    # may never answer Runtime.evaluate, and would spend the budget ahead of the page.
    # Parsed host, not a substring: a sign-in URL whose ?continue= names voice.google.com
    # is not a GV page.
    targets = [t for t in tabs
               if t.get("type") == "page" and urlparse(t.get("url", "")).hostname == "voice.google.com"
               and t.get("webSocketDebuggerUrl")]
    if not targets:
        print("mute-gv-browser: no voice.google.com page with a debugger URL", file=sys.stderr)
        return EXIT_NO_PAGE

    timeouts, muted = [], []
    try:
        asyncio.run(asyncio.wait_for(mute_all(targets, timeouts, muted), TOTAL))
    except asyncio.TimeoutError:
        print(f"mute-gv-browser: gave up after {TOTAL:g}s overall", file=sys.stderr)
        # A page that WAS muted before the cap fired is a working GV page: not a strike.
        return 0 if muted else EXIT_UNRESPONSIVE
    if muted:
        return 0
    return EXIT_UNRESPONSIVE if timeouts else 1


if __name__ == "__main__":
    sys.exit(main())

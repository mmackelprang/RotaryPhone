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
refresh-gv-cookies.sh also runs this under `timeout`, as a second guard.

Exit 0 = at least one GV tab acknowledged the mute.
Exit 1 = no GV tab, CDP unreachable, an error, or a timeout. The reason goes to stderr.
(The original swallowed every exception and exited 0, so "Browser muted" was logged
even when nothing was muted.)

Environment overrides exist for deploy/tests/repro-mute-gv-browser.sh:
  MUTE_GV_CDP_URL        default http://localhost:9224
  MUTE_GV_STEP_TIMEOUT   seconds per network step, default 5
  MUTE_GV_TOTAL_TIMEOUT  seconds for all tabs together, default 15
"""
import asyncio
import json
import os
import sys
import urllib.request

import websockets

CDP_URL = os.environ.get("MUTE_GV_CDP_URL", "http://localhost:9224").rstrip("/")
STEP = float(os.environ.get("MUTE_GV_STEP_TIMEOUT", "5"))
TOTAL = float(os.environ.get("MUTE_GV_TOTAL_TIMEOUT", "15"))

MUTE_JS = """document.querySelectorAll("audio,video").forEach(e=>{e.muted=true;e.volume=0;e.pause()});
const O=window.Audio;window.Audio=function(...a){const x=new O(...a);x.muted=true;x.volume=0;return x};
window.Audio.prototype=O.prototype;
HTMLAudioElement.prototype.play=function(){this.muted=true;this.volume=0;return Promise.resolve()};
"ok" """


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


async def mute_all(ws_urls):
    muted = 0
    for url in ws_urls:
        try:
            await mute_tab(url)
            muted += 1
        except Exception as e:  # one bad tab must not stop the others
            print(f"mute-gv-browser: tab {url}: {type(e).__name__}: {e}", file=sys.stderr)
    return muted


def main():
    try:
        with urllib.request.urlopen(f"{CDP_URL}/json", timeout=STEP) as r:
            tabs = json.loads(r.read())
    except Exception as e:
        print(f"mute-gv-browser: CDP {CDP_URL}/json unreachable: {type(e).__name__}: {e}",
              file=sys.stderr)
        return 1

    ws_urls = [t["webSocketDebuggerUrl"] for t in tabs
               if "voice.google.com" in t.get("url", "") and t.get("webSocketDebuggerUrl")]
    if not ws_urls:
        print("mute-gv-browser: no voice.google.com tab with a debugger URL", file=sys.stderr)
        return 1

    try:
        muted = asyncio.run(asyncio.wait_for(mute_all(ws_urls), TOTAL))
    except asyncio.TimeoutError:
        print(f"mute-gv-browser: gave up after {TOTAL:g}s overall", file=sys.stderr)
        return 1
    return 0 if muted else 1


if __name__ == "__main__":
    sys.exit(main())

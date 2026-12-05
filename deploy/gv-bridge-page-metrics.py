#!/usr/bin/env python3
"""Measure the GV bridge Chrome's voice.google.com page (CDP on :9224) and say whether it
has grown past the recycle threshold.

Called every 20 minutes by refresh-gv-cookies.sh (step 4, the memory recycle). Installed to
/opt/rotary-phone/ by install-gv-cookie-refresh.sh; this file in deploy/ is the canonical copy.

WHY THIS EXISTS. On 2026-12-05 Radio Console measured the bridge's GV renderer at ~2.18 GB
(1.33 GB resident, 0.84 GB swapped) after 46.5 h without a reload: JSHeapUsedSize 1.11 GB at
99.5% of the heap total (reachable objects, so GC will not return it), and 104 frames /
104 documents with only 6 iframes in the live DOM, so ~98 DETACHED FRAMES still retained,
about one every 28 minutes. A fresh tab holds ~318 MB.
(docs/prompts/2026-12-05-radioconsole-gv-bridge-renderer-memory-growth.md)

WHAT IT READS: Performance.getMetrics on the page's own target, so the figures belong to
the GV page and no renderer PID has to be guessed. `Frames` is the leak's own signal;
`JSHeapUsedSize` is the backstop. Read-only: Performance.enable / getMetrics / disable.

OUTPUT: one line per GV page on stdout, e.g.
    target=24DB1732 frames=104 documents=104 heap_mb=1061 listeners=997 nodes=3811
EXIT:
    0   every GV page is under both thresholds
    10  at least one GV page is over a threshold (the caller may recycle it)
    4   Chrome answers but lists no voice.google.com page
    1   anything else (CDP unreachable, the page did not answer, an error reply)
Every wait is bounded (the 2026-12-03 lesson): the /json fetch, the handshake, each recv,
and an overall cap. The caller adds `timeout` as well.

Env overrides (deploy/tests/repro-gv-memory-recycle.sh):
  GV_PAGE_METRICS_CDP_URL  default http://localhost:9224
  GV_MEM_MAX_FRAMES        default 30  (a fresh page has ~7; ~28 min per leaked frame)
  GV_MEM_MAX_HEAP_MB       default 500 (MiB of JSHeapUsedSize)
  GV_PAGE_METRICS_STEP     default 5   (seconds per network step)
  GV_PAGE_METRICS_TOTAL    default 12  (seconds for all pages together)
"""
import asyncio
import json
import os
import sys
import urllib.request
from urllib.parse import urlparse

import websockets

CDP_URL = os.environ.get("GV_PAGE_METRICS_CDP_URL", "http://localhost:9224").rstrip("/")
MAX_FRAMES = int(os.environ.get("GV_MEM_MAX_FRAMES", "30"))
MAX_HEAP_MB = int(os.environ.get("GV_MEM_MAX_HEAP_MB", "500"))
STEP = float(os.environ.get("GV_PAGE_METRICS_STEP", "5"))
TOTAL = float(os.environ.get("GV_PAGE_METRICS_TOTAL", "12"))

EXIT_OK, EXIT_ERROR, EXIT_NO_PAGE, EXIT_OVER = 0, 1, 4, 10


def is_gv_page(t):
    try:
        return (t.get("type") == "page" and t.get("webSocketDebuggerUrl")
                and urlparse(t.get("url", "")).hostname == "voice.google.com")
    except ValueError:
        return False


async def metrics(ws_url):
    async with websockets.connect(ws_url, open_timeout=STEP, close_timeout=1,
                                  max_size=5_000_000) as ws:
        results = []
        for i, method in enumerate(("Performance.enable", "Performance.getMetrics",
                                    "Performance.disable"), 1):
            await ws.send(json.dumps({"id": i, "method": method, "params": {}}))
            while True:
                msg = json.loads(await asyncio.wait_for(ws.recv(), STEP))
                if msg.get("id") == i:
                    if "error" in msg:
                        raise RuntimeError(f"{method}: {msg['error']}")
                    results.append(msg.get("result", {}))
                    break
        return {m["name"]: m["value"] for m in results[1].get("metrics", [])}


async def measure_all(pages):
    return [(t, await metrics(t["webSocketDebuggerUrl"])) for t in pages]


def main():
    try:
        with urllib.request.urlopen(f"{CDP_URL}/json", timeout=STEP) as r:
            pages = [t for t in json.loads(r.read()) if is_gv_page(t)]
    except Exception as e:
        print(f"gv-bridge-page-metrics: CDP {CDP_URL}/json unreachable: {type(e).__name__}: {e}",
              file=sys.stderr)
        return EXIT_ERROR
    if not pages:
        print("gv-bridge-page-metrics: no voice.google.com page", file=sys.stderr)
        return EXIT_NO_PAGE
    try:
        measured = asyncio.run(asyncio.wait_for(measure_all(pages), TOTAL))
    except Exception as e:
        print(f"gv-bridge-page-metrics: {type(e).__name__}: {e}", file=sys.stderr)
        return EXIT_ERROR

    over = False
    for t, m in measured:
        frames = int(m.get("Frames", 0))
        heap_mb = int(m.get("JSHeapUsedSize", 0)) // (1024 * 1024)
        print(f"target={t.get('id', '')[:8]} frames={frames} documents={int(m.get('Documents', 0))} "
              f"heap_mb={heap_mb} listeners={int(m.get('JSEventListeners', 0))} "
              f"nodes={int(m.get('Nodes', 0))}")
        if frames > MAX_FRAMES or heap_mb > MAX_HEAP_MB:
            over = True
    return EXIT_OVER if over else EXIT_OK


if __name__ == "__main__":
    sys.exit(main())

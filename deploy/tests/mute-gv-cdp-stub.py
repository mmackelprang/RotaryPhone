#!/usr/bin/env python3
"""A stub of the GV bridge Chrome's CDP endpoint, for repro-mute-gv-browser.sh.

Serves GET /json (the tab list) over HTTP and one websocket target, both on
ephemeral loopback ports. The ports are written to --ports-file as
"<http_port> <ws_port>" once both are listening; the harness waits for it.

--mode decides how the target behaves after Runtime.evaluate arrives:
  reply   answer it (id 1), like a healthy tab
  events  send two CDP event frames first, then answer
  hang    accept the websocket, read the request, never answer  <- the 2026-12-03 leak
  error   answer with a CDP error
  exception  answer with result.exceptionDetails (what a JS error in the page returns)
  flood   send an event frame every 0.3 s forever and never answer (only the
          overall TOTAL bound can end this)
  silent  the tab's ws URL is a raw TCP listener that never completes the
          websocket handshake (exercises open_timeout)
  notab   the tab list has no voice.google.com page

Every tab list also carries a voice.google.com SERVICE WORKER target listed BEFORE the
page, whose ws URL leads nowhere useful: the script must filter to type "page" and
never send it anything.

Browser level (for gv-bridge-tab-repair.py): GET /json/version names a browser
websocket that serves Target.createTarget (adds a NEW<n> page to the live tab list)
and Target.closeTarget (removes it). --newtab decides how a created tab behaves:
  good       Runtime.evaluate answers "complete about:blank" for the first
             --blank-polls probes (a real new tab does exactly that before it has
             navigated), then "complete https://voice.google.com/u/0/calls"
  stuck      never answers
  signedout  answers "complete https://accounts.google.com/..." (a signed-out session)
  workspace  answers "complete https://workspace.google.com/products/voice/" (where a
             signed-out voice.google.com URL is really redirected)
  neterror   answers "complete chrome-error://chromewebdata/" (box offline, DNS)
  blank      answers "complete about:blank" forever (never navigates)
  cdperror   answers every probe with a CDP error (renderer alive, command refused)
  goodthenstuck  good until any tab is closed, then never answers again
--close-fails makes Target.closeTarget of the original GV page return a CDP error
("No target with given id"), as when a target vanishes between /json and the close.

Memory recycle (gv-bridge-page-metrics.py, repro-gv-memory-recycle.sh): the GV page answers
Performance.enable/getMetrics/disable (unless --mode hang), reporting --frames and --heap-mb;
a created tab reports a fresh page (7 frames, 60 MB). --metrics-error makes the GV page's
getMetrics a CDP error. GET /api/phone/status serves {"callState": --call-state}, the shape
the RotaryPhone server returns.

Every frame received is appended to --log as one JSON line, so the harness
asserts on what the target RECEIVED, not on what the script says it did.
"""
import argparse
import asyncio
import json
import socket
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

from websockets.asyncio.server import serve

ap = argparse.ArgumentParser()
ap.add_argument("--mode", required=True,
                choices=["reply", "events", "hang", "error", "exception", "flood", "silent", "notab"])
ap.add_argument("--newtab", default="good", choices=["good", "stuck", "signedout", "workspace", "neterror", "blank", "cdperror", "goodthenstuck"])
ap.add_argument("--close-fails", action="store_true")
ap.add_argument("--blank-polls", type=int, default=1)
ap.add_argument("--frames", type=int, default=7)
ap.add_argument("--heap-mb", type=int, default=80)
ap.add_argument("--metrics-error", action="store_true")
ap.add_argument("--call-state", default="Idle")
ap.add_argument("--ports-file", required=True)
ap.add_argument("--log", required=True)
args = ap.parse_args()


def record(obj):
    with open(args.log, "a") as f:
        f.write(json.dumps(obj) + "\n")


TABS = []          # the live tab list /json serves; filled in main()
WS_PORT = None
STATE = {"created": 0, "closed": 0, "probes": {}}


async def browser(ws, msg):
    if msg["method"] == "Target.createTarget":
        STATE["created"] += 1
        tid = f"NEW{STATE['created']}"
        TABS.append({"type": "page", "url": msg["params"]["url"], "id": tid,
                     "webSocketDebuggerUrl": f"ws://127.0.0.1:{WS_PORT}/devtools/page/{tid}"})
        await ws.send(json.dumps({"id": msg["id"], "result": {"targetId": tid}}))
    elif msg["method"] == "Target.closeTarget":
        tid = msg["params"]["targetId"]
        if args.close_fails and tid == "GV":
            await ws.send(json.dumps({"id": msg["id"], "error": {"code": -32602, "message": "No target with given id found"}}))
            return
        TABS[:] = [t for t in TABS if t["id"] != tid]
        STATE["closed"] += 1
        await ws.send(json.dumps({"id": msg["id"], "result": {"success": True}}))
    else:
        await ws.send(json.dumps({"id": msg["id"], "error": {"code": -32601, "message": "stub"}}))


def metrics_reply(msg, frames, heap_mb):
    if msg["method"] != "Performance.getMetrics":
        return {"id": msg["id"], "result": {}}
    return {"id": msg["id"], "result": {"metrics": [
        {"name": "Frames", "value": frames}, {"name": "Documents", "value": frames},
        {"name": "JSHeapUsedSize", "value": heap_mb * 1024 * 1024},
        {"name": "JSEventListeners", "value": 900}, {"name": "Nodes", "value": 3000}]}}


async def new_tab(ws, msg, tid):
    n = STATE["probes"][tid] = STATE["probes"].get(tid, 0) + 1
    mode = args.newtab
    if mode == "goodthenstuck":
        mode = "stuck" if STATE["closed"] else "good"
    if mode == "stuck":
        return
    if msg["method"].startswith("Performance."):
        await ws.send(json.dumps(metrics_reply(msg, 7, 60)))
        return
    if mode == "cdperror":
        await ws.send(json.dumps({"id": msg["id"], "error": {"code": -32000, "message": "stub refuses"}}))
        return
    if mode == "signedout":
        value = "complete https://accounts.google.com/v3/signin/identifier"
    elif mode == "workspace":
        value = "complete https://workspace.google.com/products/voice/"
    elif mode == "neterror":
        value = "complete chrome-error://chromewebdata/"
    elif mode == "blank":
        value = "complete about:blank"
    elif n <= args.blank_polls:
        value = "complete about:blank"
    else:
        value = "complete https://voice.google.com/u/0/calls"
    await ws.send(json.dumps({"id": msg["id"], "result": {"result": {"type": "string", "value": value}}}))


async def target(ws):
    async for raw in ws:
        msg = json.loads(raw)
        msg["_path"] = ws.request.path
        record(msg)
        tid = ws.request.path.rsplit("/", 1)[-1]
        if ws.request.path.startswith("/devtools/browser/"):
            await browser(ws, msg)
            continue
        if tid.startswith("NEW"):
            await new_tab(ws, msg, tid)
            continue
        if tid != "GV":   # the decoy service worker and the unrelated page just answer
            await ws.send(json.dumps({"id": msg["id"], "result": {"result": {"type": "string", "value": "ok"}}}))
            continue
        if args.mode == "hang":
            continue
        if msg["method"].startswith("Performance."):
            if args.metrics_error and msg["method"] == "Performance.getMetrics":
                await ws.send(json.dumps({"id": msg["id"], "error": {"code": -32000, "message": "stub"}}))
            else:
                await ws.send(json.dumps(metrics_reply(msg, args.frames, args.heap_mb)))
            continue
        if args.mode == "flood":
            while True:
                await ws.send(json.dumps({"method": "Runtime.consoleAPICalled", "params": {}}))
                await asyncio.sleep(0.3)
        if args.mode == "events":
            await ws.send(json.dumps({"method": "Runtime.consoleAPICalled", "params": {}}))
            await ws.send(json.dumps({"method": "Page.lifecycleEvent", "params": {}}))
        if args.mode == "error":
            await ws.send(json.dumps({"id": msg["id"], "error": {"code": -32000, "message": "stub"}}))
        elif args.mode == "exception":
            await ws.send(json.dumps({"id": msg["id"], "result": {
                "result": {"type": "object", "subtype": "error"},
                "exceptionDetails": {"text": "Uncaught SyntaxError: stub"}}}))
        else:
            await ws.send(json.dumps({"id": msg["id"], "result": {"result": {"type": "string", "value": "ok"}}}))


async def main():
    global WS_PORT
    silent_sock = None
    if args.mode == "silent":
        silent_sock = socket.socket()
        silent_sock.bind(("127.0.0.1", 0))
        silent_sock.listen(8)  # accepts into the backlog; nobody ever reads or writes
        ws_port = silent_sock.getsockname()[1]
        server = None
    else:
        server = await serve(target, "127.0.0.1", 0)
        ws_port = server.sockets[0].getsockname()[1]

    WS_PORT = ws_port
    url = "about:blank" if args.mode == "notab" else "https://voice.google.com/u/0/calls"
    TABS.extend([
        {"type": "service_worker", "url": "https://voice.google.com/sw.js", "id": "SW",
         "webSocketDebuggerUrl": f"ws://127.0.0.1:{ws_port}/devtools/page/SW"},
        {"type": "page", "url": "https://example.com/", "id": "OTHER",
         "webSocketDebuggerUrl": f"ws://127.0.0.1:{ws_port}/devtools/page/OTHER"},
        {"type": "page", "url": url, "id": "GV",
         "webSocketDebuggerUrl": f"ws://127.0.0.1:{ws_port}/devtools/page/GV"},
    ])

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/api/phone/status":
                body = json.dumps({"callState": args.call_state, "dialedNumber": "",
                                   "incomingNumber": None, "callId": None}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if self.path == "/json/version":
                body = json.dumps({"Browser": "Stub/1",
                                   "webSocketDebuggerUrl": f"ws://127.0.0.1:{ws_port}/devtools/browser/B"}).encode()
            else:
                body = json.dumps(list(TABS)).encode()
            self.send_response(200 if self.path in ("/json", "/json/version") else 404)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    httpd = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()

    with open(args.ports_file + ".tmp", "w") as f:
        f.write(f"{httpd.server_address[1]} {ws_port}\n")
    import os
    os.replace(args.ports_file + ".tmp", args.ports_file)

    await asyncio.Future()


asyncio.run(main())

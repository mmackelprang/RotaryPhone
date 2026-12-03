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
ap.add_argument("--ports-file", required=True)
ap.add_argument("--log", required=True)
args = ap.parse_args()


def record(obj):
    with open(args.log, "a") as f:
        f.write(json.dumps(obj) + "\n")


async def target(ws):
    async for raw in ws:
        msg = json.loads(raw)
        msg["_path"] = ws.request.path
        record(msg)
        if args.mode == "hang":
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

    url = "about:blank" if args.mode == "notab" else "https://voice.google.com/u/0/calls"
    tabs = [
        {"type": "service_worker", "url": "https://voice.google.com/sw.js",
         "webSocketDebuggerUrl": f"ws://127.0.0.1:{ws_port}/devtools/page/SW"},
        {"type": "page", "url": "https://example.com/",
         "webSocketDebuggerUrl": f"ws://127.0.0.1:{ws_port}/devtools/page/OTHER"},
        {"type": "page", "url": url,
         "webSocketDebuggerUrl": f"ws://127.0.0.1:{ws_port}/devtools/page/GV"},
    ]

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            body = json.dumps(tabs).encode()
            self.send_response(200 if self.path == "/json" else 404)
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

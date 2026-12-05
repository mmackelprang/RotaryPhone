# The bridge Chrome's Google Voice renderer grows to over 2 GB: about 98 detached frames are retained

**From:** Radio Console session, 2026-12-05, during a resource review of the `radio` box (read-only;
nothing was changed, killed or restarted). Follows
[`2026-12-03-radioconsole-mute-gv-browser-process-leak.md`](2026-12-03-radioconsole-mute-gv-browser-process-leak.md),
which is fixed and holding: `pgrep -fc mute-gv-browser.py` returned **0**.

**Ask:** find why the `voice.google.com` renderer in the bridge Chrome grows without bound, and either
fix the cause or bound it with a recycle that cannot cost the signed-in session. Radio Console is not
asking for any particular design; the constraints below are the only hard requirements.

---

## What was measured

All readings 2026-12-05 between 14:22 and 14:27 EST, box up 6 days 4 hours.

### The box

| | |
|---|---|
| RAM | 3,651 MB total, ~655 MB available |
| Swap | **2,065 MB used** of 5,481 MB |
| Memory pressure (`/proc/pressure/memory`) | `some avg300=0.18`, `full avg300=0.17`, so low **for now** |
| Ongoing swap-in (`vmstat 5`) | ~50-58 pages/s |

Radio Console's own services were flat over the sample and are not the cause: `radio-api` ~150 MB
resident (peak 268 MB), `radio-web` ~75 MB, both up since 2026-12-03 15:48 with 0 restarts.

### The renderer

PID `437961`, `--type=renderer`, `--user-data-dir=/home/mmack/.config/gv-bridge-chrome`, elapsed
**1d 22h 27m** at 14:22 (so started about 2026-12-03 15:55, shortly after the hand repair recorded in
`KNOWN-ISSUES.md`).

| Time | VmRSS | VmSwap | Total |
|---|---|---|---|
| 14:22:46 | 1,333,944 kB | 836,884 kB | ~2.17 GB |
| 14:24:02 | 1,344,960 kB | 827,748 kB | ~2.17 GB |
| 14:27:01 | 1,360,284 kB | 822,472 kB | ~2.18 GB |

`KNOWN-ISSUES.md` records the healthy replacement tab at **about 318 MB** on 2026-12-03. Going from
318 MB to 2.18 GB in ~46.5 h is roughly **40 MB/h of steady growth**. That is an average of two
points, not a measured curve; establishing the curve is step 1 below.

This one renderer holds **833 MB of the box's 2,065 MB swap**, more than any other process by a
factor of nine.

### Inside the page (CDP on `:9224`, `Performance.getMetrics`, read-only)

| Metric | Value | Reading |
|---|---|---|
| `JSHeapUsedSize` | **1,107,005,364** (1.11 GB) | |
| `JSHeapTotalSize` | 1,113,042,944 | Used is 99.5% of total, so the heap is full of **reachable** objects. Waiting for GC will not help |
| `Documents` | **104** | |
| `Frames` | **104** | |
| `iframe` elements in the live DOM | **6** | so ~**98 frames/documents are detached but still referenced** |
| `Nodes` (CDP) / DOM `*` count | 3,811 / 1,147 | the gap is consistent with detached subtrees |
| `JSEventListeners` | 983 | |
| `<audio>`/`<video>` elements | 0 | |
| `performance.now()` | 46.5 h | the page has never reloaded since the tab was created |

98 retained frames over 46.5 h is about **one every 28 minutes**. That cadence is the strongest lead.

`/json/list` shows one child iframe target at the time of reading:
`https://accounts.google.com/RotateCookiesPage?og_pid=72&rot=3&origin=https%3A%2F%2Fvoice.google.com&exp_id=0`.

The script used is short, and every wait in it is bounded. It is reproduced at the end of this file so
the team can re-run it for a time series rather than trusting these numbers.

---

## Hypotheses, most likely first

None of these is established. Each line says what would confirm or falsify it.

1. **Google's own cookie-rotation iframe leaks.** GV (or the Google account library inside it) creates
   a `RotateCookiesPage` iframe on a schedule and removes it from the DOM, but something keeps the
   frame's window alive. That would be a Google bug that the bridge can only mitigate, not fix.
   *Confirm:* a heap snapshot's `Detached Window` / `Detached HTMLIFrameElement` entries point at
   `accounts.google.com/RotateCookiesPage`, and the frame count steps up at Google's rotation cadence.
   *Falsify:* the detached frames have another origin, or the count steps in time with one of our jobs.

2. **Our own CDP traffic triggers it.** Every 20 minutes `refresh-gv-cookies.sh` runs; it calls
   `Network.getCookies`, the mute script's `Runtime.evaluate`, and possibly a cookie refresh that drives
   the page. `CookieRetriever` and `gv-cdp.py` also attach. If any of them causes a rotation or creates
   a frame or execution context per run, the leak is ours.
   *Confirm:* frame count steps up within seconds of a `refresh-gv-cookies.sh` run (journal tag
   `gv-cookie-refresh`). Pausing the cron for two hours stops or slows the growth.
   *Note:* 20 minutes does not match the ~28-minute average, but a step on some runs and not others
   would still average out near it.

3. **The page is simply never reloaded.** GV is a single-page app built to be reloaded by a person now
   and then; 46 hours with one document is outside how it is normally used. If 1 and 2 are both
   Google-side behaviour we cannot change, a periodic reload is the fix, not a workaround.

4. **The stale extension.** `/opt/rotary-phone/ChromeExtension/` (MV3, "RotaryPhone GV Bridge",
   files dated March 2026) is still on the box and still passed by `--load-extension`. Its
   `content/gv-bridge.js` runs a 500 ms `setInterval` DOM poll. But the source was removed from the repo
   in `4e24f88`, and `deploy/gv-bridge-ensure.sh:47` notes that **Chrome has ignored `--load-extension`
   since v137** (the box runs 151). So it is probably not loaded at all.
   *Confirm or rule out in one step:* `Target.getTargets` on the browser endpoint, or `chrome://extensions`
   in the profile. If it is not loaded, close this hypothesis and consider deleting the directory and
   the flag, since a dead flag pointing at unreviewed code is how `mute-gv-browser.py` went unnoticed.

5. **Flags that keep a hidden tab fully awake.** `--disable-background-timer-throttling`,
   `--disable-renderer-backgrounding` and `--disable-backgrounding-occluded-windows` stop Chrome from
   slowing or discarding the tab. They are there for good reasons (call delivery and audio from a covered
   window), so they are not a bug. But they mean every timer in the page fires at full rate forever, which
   can magnify a slow leak. Do not remove them to "fix" memory without re-proving call delivery.

---

## How to debug it

Suggested split for a team: one agent on the **measurement** (steps 1-3), one on **attribution**
(steps 4-5), one on the **mitigation design** (the next section), which does not have to wait for root
cause.

1. **Get a curve, not two points.** Every 5 minutes for a few hours, append to a file under
   `~/.local/state/` (not the journal): timestamp, renderer `VmRSS` + `VmSwap`, and from
   `Performance.getMetrics`: `JSHeapUsedSize`, `Documents`, `Frames`, `JSEventListeners`, `Nodes`. Look
   for whether `Frames` steps up in increments of 1 and **when**: at a fixed period (Google), or aligned to
   `:00/:20/:40` (our cron), `gv-session-alarm` (every 5 min) or `gv-bridge-watchdog` (every 2 min).
2. **Correlate steps with our own jobs.** Line the step times up against the `gv-cookie-refresh` journal
   lines and the `rotary-phone` service's CDP calls. If a step follows one of our calls within a few
   seconds every time, the call is the trigger.
3. **A controlled pause.** Disable the `*/20` cron (and anything else that drives the page) for 2 hours
   while keeping the curve running. If the growth stops, the trigger is ours. Make sure the cookie
   lifetime allows the pause first; do not let the session lapse to run this.
4. **A heap snapshot, taken carefully.** `HeapProfiler.takeHeapSnapshot` on a 1+ GB heap is itself
   expensive. It needs roughly the heap size again in memory, on a box with ~650 MB free and an audio
   engine next door. Take it **early, on a fresh tab**, after growth to ~500 MB, not on the 2 GB one.
   Or take two snapshots of a fresh tab an hour apart and diff them. Look at `Detached Window`,
   `Detached HTMLIFrameElement` and their retainer chains: whatever holds the reference is the answer.
5. **Allocation by origin.** `Runtime.getHeapUsage` and the snapshot's per-context breakdown say whether
   the retained memory sits in the `voice.google.com` context or in the detached `accounts.google.com`
   contexts.

## How it could be fixed or bounded

Root cause may turn out to be Google's code, which you cannot change. So a recycle is a legitimate
outcome as well as a stopgap. The repo already has the right primitive: **`gv-bridge-tab-repair.py`
replaces the GV tab with a fresh renderer without restarting Chrome and without losing the session**
(`Target.createTarget` with `background: true`, verify it is signed in, then `Target.closeTarget` the old
one, never `activateTarget`). A memory recycle could reuse that path with a different trigger:

- **Trigger on a measurement, not a timer alone:** recycle when the renderer passes N MB (say 800 MB)
  **or** `Frames` passes M, checked from the existing 20-minute job.
- **Never during a call.** Check the call state first and defer. A recycle mid-call drops the call.
- **Rate-limit it** (the repair already allows at most one per 6 h; a memory trigger needs its own budget)
  and log one line per recycle with before and after figures, so the cadence becomes evidence.
- **Same lock discipline as the repair:** take `gv-auto-relogin`'s lock without waiting, and skip if a
  relogin holds it.
- A plain `Page.reload` is simpler but keeps the same renderer process. Measure whether it actually
  returns memory before choosing it over a new target.

If attribution finds our own CDP calls are the trigger (hypothesis 2), fix that instead. For example,
reuse one session rather than attaching per run, or call `Runtime.releaseObjectGroup` and detach cleanly.
A recycle would then only hide our own bug.

## Constraints (hard)

- **The bridge profile holds the only signed-in Google session on the box.** Never use
  `--password-store=basic` on it (it discards the `v11` cookies), never delete the profile, and never
  restart Chrome as the first resort.
- **Never `pkill -f chrome`.** It takes Radio Console's kiosk (`~/.config/radio-kiosk-chrome`, CDP
  `:9223`) with it. Match on `gv-bridge-chrome` or on the PID.
- **The box runs the audio engine, and memory, swap and log I/O there correlate with audible distortion.**
  Bound every query, write sampling output to a file rather than the journal, and do not take heap
  snapshots of the 2 GB tab.
- **Merged is not deployed.** Before reporting anything verified on the box, compare the running build's
  SHA with the commit, as you already do since the build-stamp work.

## Done means

- A curve over at least 6 hours, before and after, in the RotaryPhone repo, showing renderer memory
  bounded under whatever ceiling you choose.
- The cause named with evidence (retainer chain or a clean on/off correlation), or explicitly recorded as
  unknown with the recycle in place as the reason it no longer matters.
- An entry in `docs/KNOWN-ISSUES.md` in the same shape as the 2026-12-03 entries.
- A one-line reply here, or a Change Log line in `RADIO-CONSOLE-BT-AUDIO-BOUNDARY.md`, so the Radio
  Console session knows to re-check the box.

---

## The measurement script (read-only, every wait bounded)

Run on the box. It touches only `Performance.*` and one `Runtime.evaluate` that reads counts.

```python
import asyncio, json, urllib.request, websockets
async def main():
    tabs = json.load(urllib.request.urlopen("http://localhost:9224/json/list", timeout=3))
    page = next(t for t in tabs if t["type"] == "page" and "voice.google.com" in t["url"])
    async with websockets.connect(page["webSocketDebuggerUrl"], open_timeout=5, max_size=None) as ws:
        i = 0
        async def call(m, p=None):
            nonlocal i; i += 1
            await ws.send(json.dumps({"id": i, "method": m, "params": p or {}}))
            while True:
                r = json.loads(await asyncio.wait_for(ws.recv(), 10))
                if r.get("id") == i: return r.get("result", r.get("error"))
        await call("Performance.enable")
        m = {x["name"]: x["value"] for x in (await call("Performance.getMetrics"))["metrics"]}
        for k in ["JSHeapUsedSize", "JSHeapTotalSize", "Nodes", "JSEventListeners", "Documents", "Frames", "LayoutObjects"]:
            print(k, int(m.get(k, 0)))
        r = await call("Runtime.evaluate", {"expression": "JSON.stringify({ifr:document.querySelectorAll('iframe').length, nodes:document.getElementsByTagName('*').length, up:Math.round(performance.now()/3600000*10)/10})", "returnByValue": True})
        print("page", r["result"]["value"])
        await call("Performance.disable")
asyncio.run(asyncio.wait_for(main(), 30))
```

Invoke as `timeout 40 python3 gvmem.py`. Renderer PID and memory:
`pgrep -f 'gv-bridge-chrome.*--type=renderer'`, then `grep -E 'VmRSS|VmSwap' /proc/<pid>/status`. Pick
the renderer by its size, or match its `--renderer-client-id` against the page target, since the bridge
has several.

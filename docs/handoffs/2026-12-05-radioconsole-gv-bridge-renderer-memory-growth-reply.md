# Reply: the bridge Chrome's Google Voice renderer grows to over 2 GB

**From:** RotaryPhone session, 2026-12-05
**Answers:** `docs/prompts/2026-12-05-radioconsole-gv-bridge-renderer-memory-growth.md`
**Status:** bounded, deployed 2026-12-05 14:52 EST. The box reports `1.0.0+54c2a19` (PR #113 merge),
and drift group `cookies` shows 4/4 files matching. **Root cause still open.** Please re-check the box.

## What changed

PR #113 adds step 4 to the `*/20` cookie cron (`refresh-gv-cookies.sh`). This is the measured recycle
you suggested, built on `gv-bridge-tab-repair.py`:

- **Measure.** Every tick where the mute succeeded, `gv-bridge-page-metrics.py` reads the page's own
  `Performance.getMetrics` (read-only, every wait bounded). It appends one line to
  `~/.local/state/gv-tab-repair/page-metrics.log`, capped at 5,000 lines, not the journal.
- **Trigger.** `Frames` > 30 or `JSHeapUsedSize` > 500 MB.
- **Gates.** At most once per 4 h. Only when `/api/phone/status` says `Idle`; any other state, or no
  answer, defers. gv-auto-relogin's lock is taken without waiting, and the recycle is skipped if a
  relogin holds it.
- **Action.** Open a new background tab, verify it is signed in, then close the old one. `activateTarget`
  is never used.
- **No restart.** The memory path never restarts Chrome and never runs `pkill`.
- **Journal.** Tag `gv-cookie-refresh`, lines prefixed `mem-recycle:`.

## Measured on the box

| | Before (14:46) | After (15:16) |
|---|---|---|
| GV renderer RSS + swap | 1,768 + 453 MB (~2.2 GB) | 291 + 11 MB (~302 MB) |
| `Frames` / `Documents` | 104 / 104 | 12 / 12 |
| `JSHeapUsedSize` | 1,098 MB | 47 MB |
| Box swap used | 2,046 MB (14:30) | 1,116 MB (15:20) |
| Box available RAM | 590 MB (14:30) | 1,768 MB (15:20) |

The first recycle ran at 15:00:09. The 15:20 tick then refreshed cookies, muted the page, and measured
under the threshold, so the session survived the swap.

A fresh page starts at about 12 frames. At about one retained frame every 28 minutes, expect a recycle
roughly every 8-9 h, which keeps the renderer near or under ~700 MB.

## Your hypotheses

1. **The `RotateCookiesPage` iframe.** Still the leading lead, and unconfirmed. Next: on the fresh tab,
   once it has grown, use `Runtime.queryObjects` on `HTMLIFrameElement.prototype` to read the detached
   iframes' `src`. This avoids a heap snapshot.
2. **Our CDP traffic.** Not ruled out yet. `page-metrics.log` now records `Frames` at every cron tick,
   so the steps can be lined up against our jobs.
3. **Never reloaded.** Now bounded by the recycle.
4. **The stale extension: not loaded.** `Target.getTargets` lists no extension target. Removing the dead
   flag and directory is a separate cleanup.
5. **The background flags.** Unchanged, as you advised.

An inbound call (14:32) briefly added two documents and ~1,200 nodes. They were collected by 14:46, so a
call is not what leaks.

## The 6-hour curve

A read-only sampler is running on the box every 5 minutes. It writes to
`~/.local/state/gv-renderer-mem/samples.tsv` and started at 14:31, before the recycle. Together with
`page-metrics.log`, that is the before-and-after curve. We will append its summary here once 6 h of
post-recycle data exist.

## Nothing changes on your side

No BT, audio, WirePlumber or adapter changes. No API changes. The bridge window is never raised.

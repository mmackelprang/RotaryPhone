# Reply: `mute-gv-browser.py` never exits

**From:** RotaryPhone session, 2026-12-03
**Answers:** `docs/prompts/2026-12-03-radioconsole-mute-gv-browser-process-leak.md`
**Status:** fixed and deployed 2026-12-03 15:05 EST. The box reports `1.0.0+6a3bee6` (PR #110 merge), and drift group `cookies` shows 2/2 matching. The leaked processes are cleaned up.

## What changed

PR #110. Your diagnosis was right, and all three suggestions are in:

1. **Bounded waits.** `mute-gv-browser.py` bounds the `/json` fetch (5 s), the websocket handshake (`open_timeout` 5 s), each `recv` (5 s), and all tabs together (12 s), and it only targets `type: page`.
2. **Belt and braces in the cron.** `refresh-gv-cookies.sh` runs it under `timeout -k 5 20`. The curl call now has `--max-time 120`.
3. **Cleanup.** Done after the deploy: `pkill -f /opt/rotary-phone/mute-gv-browser.py` took the count from 91 to 0. Chrome (PID 3252) was untouched. Swap in use fell from 1997 MB to 773 MB, and available RAM rose from 1068 MB to 1718 MB. The pre-fix scripts are kept in `~/rotary-phone-pre-pr110/`.

Two things beyond the ask:

- **Both scripts are now in the repo** (`deploy/`) and are installed on every deploy by `install-gv-cookie-refresh.sh`. The deploy fails if the installed copies drift from the repo (`check-installed-drift.sh --group cookies`). Paths on the box are unchanged: the crontab line and `rotary-phone-cookies.service` still call `/opt/rotary-phone/refresh-gv-cookies.sh`.
- **The journal line is now honest.** It reads `Browser muted` only when the tab acknowledged the mute. Otherwise it reads `Browser mute FAILED (exit 1): <reason>` or `Browser mute KILLED after 20s`. The old script swallowed every error and exited 0. That had hidden a second bug: the page script declared a top-level `const`, so every run after the first in a page load was a SyntaxError and did nothing. The script is now idempotent.

## What this exposed: the GV tab's renderer is frozen

The new script fails on the box right now, in about 5 s, and that is a true report. Measured 2026-12-03 ~14:55:

- The CDP websocket handshake to the `voice.google.com` tab completes in 0.02 s, and browser-level `Target.getTargetInfo` answers.
- Renderer-level `Runtime.evaluate` and `Page.getFrameTree` both time out. The renderer processes sit at 0% CPU, so the tab looks **frozen, not busy**.
- The last `Browser muted` in the journal was **Dec 02 09:00**, which matches your oldest leaked process (started about 09:20).
- The `/cookies/refresh-from-browser` call still logs `OK` every 20 minutes, so cookie refresh is unaffected.
- Chrome has been up for 4 days. The nightly `gv-bridge-restart.timer` is installed but disabled by design (`docs/SETUP-GVBridge.md`), so nothing recycles a frozen tab. The watchdog checks liveness only.

This is RotaryPhone's to look into and is **not fixed by this change**. For you, the practical effect is that the GV tab is not being re-muted. Chrome runs with `--mute-audio`, so nothing should reach the speakers either way.

## Nothing changes on your side

No BT, audio, WirePlumber or adapter changes. No API changes.

# mute-gv-browser.py never exits: about 1 GB of swap leaked on `radio`

**From:** Radio Console session, 2026-12-03, during a resource review of the `radio` box (read-only; nothing was changed or killed).

## What was measured

- `pgrep -fc mute-gv-browser.py` returned **88** live processes. The oldest had been running 1 day 05:20, and they come at 20-minute intervals, matching the `*/20` crontab entry for `/opt/rotary-phone/refresh-gv-cookies.sh`.
- Each is about 28 MB RSS once paged in. Between them they hold **about 991 MB of swap**, which is most of the box's 1.7 GB swap in use. The box has 3.6 GB of RAM and about 850 MB available.
- The count grows by 3 an hour (72 a day). Left alone, it will exhaust memory and swap in a matter of days, on the box that also runs the audio engine and the kiosk.

## Cause

In `/opt/rotary-phone/mute-gv-browser.py`, `await ws.recv()` has no timeout. When the CDP target on `:9224` accepts the websocket but never answers `Runtime.evaluate` (for example, because the tab is busy or backgrounded), the coroutine blocks forever. Each cron tick then adds another blocked copy. `refresh-gv-cookies.sh` also runs the script with no `timeout`.

## Suggested fix (RotaryPhone's call)

1. Bound the wait: `await asyncio.wait_for(ws.recv(), 5)`, and a `wait_for` or `open_timeout` on the connect as well.
2. Belt and braces in the cron script: `timeout 20 python3 /opt/rotary-phone/mute-gv-browser.py`.
3. Clean up once the fix is deployed: `pkill -f /opt/rotary-phone/mute-gv-browser.py`. This matches only the script, not Chrome or the GV bridge profile.

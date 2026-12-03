#!/bin/bash
# =============================================================================
# Auto-refresh GV cookies + mute the GV browser tab.
#
# Callers (both box-side, neither changed by this repo):
#   crontab:                       */20 * * * * /opt/rotary-phone/refresh-gv-cookies.sh
#   rotary-phone-cookies.service:  ExecStart=/opt/rotary-phone/refresh-gv-cookies.sh
# Installed there by install-gv-cookie-refresh.sh; this file in deploy/ is the
# canonical copy. Until 2026-12-03 both scripts existed only on the box.
#
# ⚠ NOTHING IN HERE MAY WAIT UNBOUNDED. This script runs every 20 minutes whether
# or not the last run finished, so any wait without a bound accumulates one stuck
# process per tick. That happened: mute-gv-browser.py blocked forever on a silent
# CDP tab and 88 copies held about 1 GB of swap
# (docs/prompts/2026-12-03-radioconsole-mute-gv-browser-process-leak.md).
# Hence curl --max-time, and `timeout` around the Python, which bounds its own
# waits too. Defence in depth, because the second guard is what holds when someone
# edits the first.
#
# Exit status is always 0, as before: results go to the journal (tag
# gv-cookie-refresh), and rotary-phone-cookies.service has never had to interpret
# failure from this script.
#
# 3. SELF-REPAIR OF A STUCK GV PAGE (added after 2026-12-02, when the bridge's GV page
#    stopped running for 30+ hours and only this script's mute step could see it; the
#    2-minute watchdog checks only that a Chrome process exists).
#    The mute step's exit code is the detector: 3 = GV page listed but not answering,
#    124/137 = the mute had to be killed, 4 = no GV page at all. Each is a STRIKE; a
#    mute that succeeds clears the strikes; anything else (Chrome down -> watchdog) is
#    neutral. At GV_TAB_REPAIR_STRIKES consecutive strikes (default 3 = one hour), and
#    at most once per GV_TAB_REPAIR_COOLDOWN seconds (default 6 h), it runs
#    gv-bridge-tab-repair.py, which swaps in a fresh tab and verifies it:
#      repair 0 -> REPAIRED
#      repair 3 -> the new tab is stuck too: restart Chrome through the existing nightly
#                  unit (systemctl --user start --no-block gv-bridge-restart.service), so
#                  it relaunches in the user session where the GNOME extension lowers it
#      repair 4 -> landed on Google sign-in: NO restart (cannot fix a sign-out; the
#                  session alarm and auto-relogin own that), logged loudly
#    The cooldown is stamped BEFORE the attempt, so a repair that fails or hangs cannot
#    be retried every tick. flock keeps the cron and rotary-phone-cookies.service from
#    repairing at once.
#
# Test overrides (deploy/tests/repro-mute-gv-browser.sh, repro-gv-tab-repair.sh):
#   GV_COOKIE_REFRESH_URL  MUTE_GV_SCRIPT  MUTE_GV_HARD_LIMIT  GV_REFRESH_CURL_MAX
#   GV_TAB_REPAIR_SCRIPT  GV_TAB_REPAIR_STRIKES  GV_TAB_REPAIR_COOLDOWN
#   GV_TAB_REPAIR_STATE_DIR  GV_TAB_REPAIR_HARD_LIMIT  GV_BRIDGE_RESTART_CMD
# =============================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REFRESH_URL="${GV_COOKIE_REFRESH_URL:-http://localhost:5004/api/gvbridge/cookies/refresh-from-browser}"
MUTE_SCRIPT="${MUTE_GV_SCRIPT:-${HERE}/mute-gv-browser.py}"
MUTE_LIMIT="${MUTE_GV_HARD_LIMIT:-20}"
CURL_MAX="${GV_REFRESH_CURL_MAX:-120}"
REPAIR_SCRIPT="${GV_TAB_REPAIR_SCRIPT:-${HERE}/gv-bridge-tab-repair.py}"
REPAIR_STRIKES="${GV_TAB_REPAIR_STRIKES:-3}"
REPAIR_COOLDOWN="${GV_TAB_REPAIR_COOLDOWN:-21600}"
REPAIR_LIMIT="${GV_TAB_REPAIR_HARD_LIMIT:-90}"
STATE_DIR="${GV_TAB_REPAIR_STATE_DIR:-${HOME}/.local/state/gv-tab-repair}"
log() { logger -t gv-cookie-refresh "$1"; }
restart_bridge() {
  if [ -n "${GV_BRIDGE_RESTART_CMD:-}" ]; then
    bash -c "$GV_BRIDGE_RESTART_CMD"
  else
    # cron provides no XDG_RUNTIME_DIR, and systemctl --user needs it to find the manager.
    XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" \
      systemctl --user start --no-block gv-bridge-restart.service
  fi
}

# 1. Refresh cookies via CDP. Under 20 minutes, so a slow refresh cannot overlap the next tick.
RESULT=$(curl -s --max-time "$CURL_MAX" -X POST "$REFRESH_URL" \
  -H "Content-Type: application/json" -d "{}" 2>&1)
CURL_RC=$?
if echo "$RESULT" | grep -q "refreshed.*true"; then
  logger -t gv-cookie-refresh "OK: $RESULT"
else
  logger -t gv-cookie-refresh "FAILED (curl exit $CURL_RC): $RESULT"
fi

# 2. Mute the GV browser tab. -k: SIGKILL 5s after the SIGTERM if it ignores the TERM.
MUTE_OUT=$(timeout -k 5 "$MUTE_LIMIT" python3 "$MUTE_SCRIPT" 2>&1)
MUTE_RC=$?
case "$MUTE_RC" in
  0)       log "Browser muted" ;;
  124|137) log "Browser mute KILLED after ${MUTE_LIMIT}s (exit $MUTE_RC): $MUTE_OUT" ;;
  *)       log "Browser mute FAILED (exit $MUTE_RC): $MUTE_OUT" ;;
esac

# 3. Self-repair of a stuck GV page (see the header). Everything below is best-effort:
#    a state-dir problem is logged and skipped, never allowed to change the exit status.
mkdir -p "$STATE_DIR" 2>/dev/null || { log "tab-repair: cannot create ${STATE_DIR}; skipped"; exit 0; }
exec 8>>"${STATE_DIR}/lock"
flock -n 8 || { log "tab-repair: another run holds the lock; skipped"; exit 0; }

STRIKES_FILE="${STATE_DIR}/strikes"
LAST_FILE="${STATE_DIR}/last-repair"
strikes=$(cat "$STRIKES_FILE" 2>/dev/null); case "$strikes" in ''|*[!0-9]*) strikes=0 ;; esac

case "$MUTE_RC" in
  0)           strikes=0 ;;
  3|4|124|137) strikes=$((strikes + 1)) ;;
  *)           : ;;   # Chrome down or an error reply: not a stuck page; the watchdog owns Chrome down
esac
echo "$strikes" > "$STRIKES_FILE"

if [ "$strikes" -ge "$REPAIR_STRIKES" ]; then
  now=$(date +%s)
  last=$(cat "$LAST_FILE" 2>/dev/null); case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ $((now - last)) -lt "$REPAIR_COOLDOWN" ]; then
    log "tab-repair: GV page stuck for ${strikes} ticks, but last repair was $((now - last))s ago (cooldown ${REPAIR_COOLDOWN}s); waiting"
  else
    echo "$now" > "$LAST_FILE"
    log "tab-repair: GV page stuck for ${strikes} consecutive ticks; replacing the tab"
    REPAIR_OUT=$(timeout -k 5 "$REPAIR_LIMIT" python3 "$REPAIR_SCRIPT" 2>&1)
    REPAIR_RC=$?
    case "$REPAIR_RC" in
      0) log "tab-repair: REPAIRED: $REPAIR_OUT"; echo 0 > "$STRIKES_FILE" ;;
      3) log "tab-repair: new tab stuck too, RESTARTING bridge Chrome: $REPAIR_OUT"
         if RESTART_OUT=$(restart_bridge 2>&1); then
           log "tab-repair: bridge restart requested"; echo 0 > "$STRIKES_FILE"
         else
           log "tab-repair: bridge restart request FAILED: $RESTART_OUT"
         fi ;;
      4) log "tab-repair: GV is SIGNED OUT (new tab went to sign-in); not restarting, the session alarm owns this: $REPAIR_OUT" ;;
      *) log "tab-repair: repair FAILED (exit $REPAIR_RC): $REPAIR_OUT" ;;
    esac
  fi
fi

exit 0

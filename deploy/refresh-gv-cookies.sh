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
# Test overrides (deploy/tests/repro-mute-gv-browser.sh):
#   GV_COOKIE_REFRESH_URL  MUTE_GV_SCRIPT  MUTE_GV_HARD_LIMIT  GV_REFRESH_CURL_MAX
# =============================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REFRESH_URL="${GV_COOKIE_REFRESH_URL:-http://localhost:5004/api/gvbridge/cookies/refresh-from-browser}"
MUTE_SCRIPT="${MUTE_GV_SCRIPT:-${HERE}/mute-gv-browser.py}"
MUTE_LIMIT="${MUTE_GV_HARD_LIMIT:-20}"
CURL_MAX="${GV_REFRESH_CURL_MAX:-120}"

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
  0)       logger -t gv-cookie-refresh "Browser muted" ;;
  124|137) logger -t gv-cookie-refresh "Browser mute KILLED after ${MUTE_LIMIT}s (exit $MUTE_RC): $MUTE_OUT" ;;
  *)       logger -t gv-cookie-refresh "Browser mute FAILED (exit $MUTE_RC): $MUTE_OUT" ;;
esac

exit 0

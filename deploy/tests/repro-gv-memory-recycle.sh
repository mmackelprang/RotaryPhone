#!/usr/bin/env bash
# Harness for the GV page memory recycle: gv-bridge-page-metrics.py, and step 4 of
# refresh-gv-cookies.sh. Loopback only, ephemeral ports, every state file under a temp dir.
# Never touches a real Chrome, the real server or systemd.
#
# The incident: docs/prompts/2026-12-05-radioconsole-gv-bridge-renderer-memory-growth.md
# (the bridge's GV renderer at ~2.18 GB after 46.5 h, ~98 detached frames retained).
#
# Assertions read exit codes, the stub's record of what Chrome RECEIVED, the stub's live
# tab list, the journal lines a fake `logger` captured, and the state files.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DEPLOY="${HERE}/.."
METRICS="${DEPLOY}/gv-bridge-page-metrics.py"
REFRESH="${DEPLOY}/refresh-gv-cookies.sh"

WORK="$(mktemp -d)"
STUB_PID=""
stop_stub() { [ -n "$STUB_PID" ] && { kill "$STUB_PID" 2>/dev/null; wait "$STUB_PID" 2>/dev/null; }; STUB_PID=""; }
cleanup() { stop_stub; rm -rf "$WORK"; }
trap cleanup EXIT

fail=0; cases=0
check() {
    cases=$((cases + 1))
    if [ "$2" = "$3" ]; then printf '  PASS %s\n' "$1"
    else printf '  FAIL %s: expected [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi
}
has() { case "$2" in *"$1"*) echo yes ;; *) echo "no: $2" ;; esac; }
hasnt() { case "$2" in *"$1"*) echo "no: $2" ;; *) echo yes ;; esac; }

STUB_LOG="$WORK/stub.jsonl"
start_stub() { # start_stub MODE [stub args...] -> CDP_URL
    stop_stub; rm -f "$WORK/ports"; : > "$STUB_LOG"
    python3 "$HERE/mute-gv-cdp-stub.py" --mode "$@" --ports-file "$WORK/ports" --log "$STUB_LOG" 2>"$WORK/stub.err" &
    STUB_PID=$!
    for _ in $(seq 1 50); do [ -s "$WORK/ports" ] && break; sleep 0.1; done
    [ -s "$WORK/ports" ] || { echo "stub failed to start:"; cat "$WORK/stub.err"; exit 2; }
    CDP_URL="http://127.0.0.1:$(cut -d' ' -f1 "$WORK/ports")"
}
gv_pages() {
    python3 -c 'import json,sys,urllib.request
print(" ".join(t["id"] for t in json.load(urllib.request.urlopen(sys.argv[1]+"/json")) if t["type"]=="page" and "voice.google.com" in t["url"]))' "$CDP_URL"
}
sent() { grep -c "\"method\": \"$1\"" "$STUB_LOG" || true; }
methods_to_gv() { python3 -c 'import json,sys
print(" ".join(sorted({json.loads(l)["method"] for l in open(sys.argv[1]) if json.loads(l).get("_path")=="/devtools/page/GV"})))' "$STUB_LOG"; }

DEAD_PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
export GV_PAGE_METRICS_STEP=1 GV_PAGE_METRICS_TOTAL=3
export GV_TAB_REPAIR_STEP=1 GV_TAB_REPAIR_POLL_SECS=0.2 GV_TAB_REPAIR_LOAD_SECS=2
export MUTE_GV_STEP_TIMEOUT=1 MUTE_GV_TOTAL_TIMEOUT=3
run_metrics() { OUT="$(GV_PAGE_METRICS_CDP_URL="$CDP_URL" timeout 20 python3 "$METRICS" 2>"$WORK/m.err")"; RC=$?; ERR="$(cat "$WORK/m.err")"; }

# ---- the metrics script on its own ----
echo "== M1: a fresh-sized page is under both thresholds -> 0, one figures line"
start_stub reply; run_metrics
check "M1 exit 0" 0 "$RC"
check "M1 figures line" "target=GV frames=7 documents=7 heap_mb=80 listeners=900 nodes=3000" "$OUT"
check "M1 READ-ONLY: only Performance.* reached the page" "Performance.disable Performance.enable Performance.getMetrics" "$(methods_to_gv)"
check "M1 only the GV page was measured (not the worker, not the other site)" 3 "$(grep -c '"_path"' "$STUB_LOG")"

echo "== M2: retained frames past the threshold -> 10"
start_stub reply --frames 31; run_metrics
check "M2 exit 10" 10 "$RC"
start_stub reply --frames 30; run_metrics   # not inside $(): the stub would hold its pipe open
check "M2 a page at exactly the threshold is not over" 0 "$RC"

echo "== M3: heap past the threshold with few frames -> 10 (the backstop)"
start_stub reply --heap-mb 501; run_metrics
check "M3 exit 10" 10 "$RC"
check "M3 thresholds are configurable" 0 "$(GV_MEM_MAX_HEAP_MB=600 GV_PAGE_METRICS_CDP_URL="$CDP_URL" timeout 20 python3 "$METRICS" >/dev/null 2>&1; echo $?)"

echo "== M4: no GV page -> 4"
start_stub notab; run_metrics
check "M4 exit 4" 4 "$RC"

echo "== M5: a page that never answers -> 1, within the bound"
start_stub hang; t0=$(date +%s); run_metrics; t1=$(date +%s)
check "M5 exit 1" 1 "$RC"
check "M5 gave up on its own within its caps" yes "$([ $((t1 - t0)) -le 6 ] && echo yes || echo "no: $((t1 - t0))s")"

echo "== M6: getMetrics answers with an error -> 1"
start_stub reply --metrics-error; run_metrics
check "M6 exit 1" 1 "$RC"
check "M6 stderr names the method" yes "$(has 'Performance.getMetrics' "$ERR")"

echo "== M7: Chrome down -> 1"
stop_stub; CDP_URL="http://127.0.0.1:${DEAD_PORT}"; run_metrics
check "M7 exit 1" 1 "$RC"

# ---- step 4 of the wrapper: real mute, real metrics, real repair, against the stub ----
mkdir -p "$WORK/bin"
cat > "$WORK/bin/logger" <<EOF
#!/bin/sh
shift 2; echo "\$*" >> "$WORK/journal"
EOF
chmod +x "$WORK/bin/logger"
STATE="$WORK/state"
reset() { rm -rf "$STATE" "$WORK/calls" "$WORK/relogin.lock"; }
tick() { # env-prefixed: STATUS_URL to override the phone status endpoint
    : > "$WORK/journal"
    PATH="$WORK/bin:$PATH" GV_COOKIE_REFRESH_URL="http://127.0.0.1:${DEAD_PORT}/x" GV_REFRESH_CURL_MAX=1 \
      MUTE_GV_CDP_URL="$CDP_URL" GV_TAB_REPAIR_CDP_URL="$CDP_URL" GV_PAGE_METRICS_CDP_URL="$CDP_URL" \
      GV_PHONE_STATUS_URL="${STATUS_URL:-$CDP_URL/api/phone/status}" \
      GV_TAB_REPAIR_STATE_DIR="$STATE" GV_TAB_REPAIR_MIN_GAP=0 \
      GV_BRIDGE_RESTART_CMD="echo restart >> '$WORK/calls'" GV_RELOGIN_LOCK_FILE="$WORK/relogin.lock" \
      timeout 60 bash "$REFRESH"; TICK_RC=$?
    [ "$TICK_RC" -eq 0 ] || BAD_RCS="${BAD_RCS} ${TICK_RC}"
    JOURNAL="$(cat "$WORK/journal")"
}
BAD_RCS=""   # every tick's exit status that was not 0; asserted empty at the end
hist_lines() { wc -l < "$STATE/page-metrics.log" 2>/dev/null | tr -d ' ' || echo 0; }

echo "== X1: page under threshold -> no recycle, one history line"
reset; start_stub reply; tick
check "X1 mute ok" yes "$(has 'Browser muted' "$JOURNAL")"
check "X1 nothing about mem-recycle in the journal" yes "$(hasnt mem-recycle "$JOURNAL")"
check "X1 one history line, rc=0, with the figures" yes "$(has 'rc=0	target=GV frames=7' "$(cat "$STATE/page-metrics.log")")"
check "X1 no tab created" 0 "$(sent Target.createTarget)"
check "X1 wrapper exits 0" 0 "$TICK_RC"

echo "== X2: over threshold, phone Idle -> RECYCLED, before and after logged"
reset; start_stub reply --frames 104 --heap-mb 1061; tick
check "X2 journal says RECYCLED" yes "$(has 'mem-recycle: RECYCLED' "$JOURNAL")"
check "X2 before figures logged" yes "$(has 'before: target=GV frames=104' "$JOURNAL")"
check "X2 after figures are the fresh tab" yes "$(has 'after: target=NEW1 frames=7' "$JOURNAL")"
check "X2 old page closed, only the new one listed" NEW1 "$(gv_pages)"
check "X2 opened in the background, never activated" "1 0" "$(grep -c '"background": true' "$STUB_LOG") $(sent Target.activateTarget)"
check "X2 recycle stamped" yes "$([ -s "$STATE/last-mem-recycle" ] && echo yes || echo no)"
check "X2 the stuck-page cooldown is NOT spent by a memory recycle" no "$([ -e "$STATE/last-repair" ] && echo yes || echo no)"
check "X2 no restart" "" "$(cat "$WORK/calls" 2>/dev/null)"

echo "== X3: over again within the cooldown -> waits, no second recycle"
GV_MEM_MAX_FRAMES=5 tick   # the fresh tab's 7 frames are 'over' at this threshold
check "X3 journal explains the cooldown" yes "$(has 'cooldown' "$JOURNAL")"
check "X3 still only one tab ever created" 1 "$(sent Target.createTarget)"
echo "== X3b: ...and recycles again once the cooldown has passed"
GV_MEM_MAX_FRAMES=5 GV_MEM_RECYCLE_COOLDOWN=0 tick
check "X3b second recycle" 2 "$(sent Target.createTarget)"
check "X3b journal says RECYCLED" yes "$(has 'mem-recycle: RECYCLED' "$JOURNAL")"

echo "== X4: over threshold during a call -> DEFERRED, budget not spent"
reset; start_stub reply --frames 104 --call-state InCall; tick
check "X4 journal says DEFERRED with the state" yes "$(has "DEFERRED: phone call state is 'InCall'" "$JOURNAL")"
check "X4 no tab created" 0 "$(sent Target.createTarget)"
check "X4 not stamped" no "$([ -e "$STATE/last-mem-recycle" ] && echo yes || echo no)"
for st in Ringing Dialing; do
    reset; start_stub reply --frames 104 --call-state "$st"; tick
    check "X4 $st defers too" 0 "$(sent Target.createTarget)"
    check "X4 $st deferred BECAUSE of the call state" yes "$(has "DEFERRED: phone call state is '$st'" "$JOURNAL")"
done

echo "== X5: phone status unreachable -> DEFERRED (fail safe), not recycled"
reset; start_stub reply --frames 104; STATUS_URL="http://127.0.0.1:${DEAD_PORT}/api/phone/status" tick
check "X5 journal says unknown" yes "$(has "call state is 'unknown'" "$JOURNAL")"
check "X5 no tab created" 0 "$(sent Target.createTarget)"

echo "== X6: gv-auto-relogin holds its lock -> deferred, not stamped; recycles once free"
reset; start_stub reply --frames 104
exec 6>>"$WORK/relogin.lock"; flock 6
tick
check "X6 journal names relogin" yes "$(has 'mem-recycle: gv-auto-relogin is running' "$JOURNAL")"
check "X6 no tab created" 0 "$(sent Target.createTarget)"
check "X6 not stamped" no "$([ -e "$STATE/last-mem-recycle" ] && echo yes || echo no)"
exec 6>&-
tick
check "X6 recycles on the next tick" yes "$(has 'mem-recycle: RECYCLED' "$JOURNAL")"

echo "== X7: the mute failed (stuck page) -> step 4 does not run; that page is step 3's"
reset; start_stub hang; tick
check "X7 mute failed" yes "$(has 'Browser mute FAILED (exit 3)' "$JOURNAL")"
check "X7 no metrics taken" "" "$(cat "$STATE/page-metrics.log" 2>/dev/null)"
check "X7 nothing about mem-recycle" yes "$(hasnt mem-recycle "$JOURNAL")"

echo "== X8: the new tab never answers -> recycle FAILED, old page kept, Chrome NOT restarted"
reset; start_stub reply --frames 104 --newtab stuck; tick
check "X8 journal says NOT restarting" yes "$(has 'recycle FAILED (repair exit 3), NOT restarting' "$JOURNAL")"
check "X8 old GV page kept" GV "$(gv_pages)"
check "X8 no restart" "" "$(cat "$WORK/calls" 2>/dev/null)"
check "X8 stamped, so a failing recycle is not retried every tick" yes "$([ -s "$STATE/last-mem-recycle" ] && echo yes || echo no)"
echo "== X8b: the new tab lands signed out -> no restart either"
reset; start_stub reply --frames 104 --newtab signedout; tick
check "X8b journal says FAILED (repair exit 4)" yes "$(has 'repair exit 4' "$JOURNAL")"
check "X8b old GV page kept, no restart" "GV " "$(gv_pages) $(cat "$WORK/calls" 2>/dev/null)"

echo "== X9: metrics unavailable -> logged, nothing recycled"
reset; start_stub reply --metrics-error; tick
check "X9 journal says unavailable" yes "$(has 'mem-recycle: page metrics unavailable (exit 1)' "$JOURNAL")"
check "X9 history records rc=1" yes "$(has 'rc=1' "$(cat "$STATE/page-metrics.log")")"
check "X9 no tab created" 0 "$(sent Target.createTarget)"

echo "== X11: the metrics script hangs -> the wrapper's own timeout ends it, tick exits 0"
reset; start_stub reply --frames 104
printf 'import time\ntime.sleep(300)\n' > "$WORK/hang-metrics.py"
t0=$(date +%s)
GV_PAGE_METRICS_SCRIPT="$WORK/hang-metrics.py" GV_PAGE_METRICS_HARD_LIMIT=1 tick
t1=$(date +%s)
check "X11 tick returned promptly (the timeout layer held)" yes "$([ $((t1 - t0)) -le 20 ] && echo yes || echo "no: $((t1 - t0))s")"
check "X11 journal records the killed metrics run" yes "$(has 'page metrics unavailable (exit 124)' "$JOURNAL")"
check "X11 no stray metrics process left" 0 "$(pgrep -fc "$WORK/hang-metrics.py" || true)"
check "X11 no tab created" 0 "$(sent Target.createTarget)"

echo "== X12: after a recycle the relogin lock is free again (not leaked to a child)"
reset; start_stub reply --frames 104; tick
check "X12 recycled" yes "$(has 'mem-recycle: RECYCLED' "$JOURNAL")"
check "X12 lock can be taken without waiting" 0 "$(flock -n "$WORK/relogin.lock" true; echo $?)"

echo "== X13: odd last-mem-recycle stamps are read through num(), never a silent skip"
for v in abc 08 "" 99999999999999999999999 "$(( $(date +%s) + 86400 ))"; do
    reset; mkdir -p "$STATE"; printf '%s' "$v" > "$STATE/last-mem-recycle"
    start_stub reply --frames 104; tick
    check "X13 stamp '${v}' -> recycles" yes "$(has 'mem-recycle: RECYCLED' "$JOURNAL")"
done
reset; mkdir -p "$STATE"; date +%s > "$STATE/last-mem-recycle"
start_stub reply --frames 104; tick
check "X13 a real recent stamp still holds the cooldown" 0 "$(sent Target.createTarget)"

echo "== X10: the history is capped"
reset; start_stub reply
for _ in 1 2 3 4 5; do GV_PAGE_METRICS_LOG_LINES=3 tick; done
check "X10 three lines kept" 3 "$(hist_lines)"
stop_stub
check "every tick of the wrapper exited 0" "" "$BAD_RCS"

echo
if [ "$fail" -eq 0 ]; then echo "ALL ${cases} CHECKS PASSED"; else echo "FAILURES (of ${cases} checks)"; fi
exit "$fail"

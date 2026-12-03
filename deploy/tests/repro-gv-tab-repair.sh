#!/usr/bin/env bash
# Harness for the stuck-GV-page self-repair: gv-bridge-tab-repair.py, and the strike /
# cooldown / restart ladder in refresh-gv-cookies.sh. Loopback only, ephemeral ports,
# every state file under a temp dir. Never touches a real Chrome or systemd.
#
# The incident (docs/KNOWN-ISSUES.md): 2026-12-02 ~09:20 the bridge's GV page stopped
# running for 30+ hours. Repaired by hand on 2026-12-03 by opening a background tab and
# closing the stuck one. That hand repair's first check accepted "complete about:blank"
# from the new tab before it had navigated; case R2 pins that.
#
# Assertions read exit codes, the stub's record of what Chrome RECEIVED, the stub's
# live tab list, and the journal lines a fake `logger` captured.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DEPLOY="${HERE}/.."
REPAIR="${DEPLOY}/gv-bridge-tab-repair.py"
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

STUB_LOG="$WORK/stub.jsonl"
start_stub() { # start_stub MODE [stub args...] -> CDP_URL
    stop_stub; rm -f "$WORK/ports"; : > "$STUB_LOG"
    python3 "$HERE/mute-gv-cdp-stub.py" --mode "$@" --ports-file "$WORK/ports" --log "$STUB_LOG" 2>"$WORK/stub.err" &
    STUB_PID=$!
    for _ in $(seq 1 50); do [ -s "$WORK/ports" ] && break; sleep 0.1; done
    [ -s "$WORK/ports" ] || { echo "stub failed to start:"; cat "$WORK/stub.err"; exit 2; }
    CDP_URL="http://127.0.0.1:$(cut -d' ' -f1 "$WORK/ports")"
}
gv_pages() { # ids of the voice.google.com pages the stub lists now
    python3 -c 'import json,sys,urllib.request
print(" ".join(t["id"] for t in json.load(urllib.request.urlopen(sys.argv[1]+"/json")) if t["type"]=="page" and "voice.google.com" in t["url"]))' "$CDP_URL"
}
sent() { grep -c "\"method\": \"$1\"" "$STUB_LOG" || true; }
closed() { python3 -c 'import json,sys
print(" ".join(json.loads(l)["params"]["targetId"] for l in open(sys.argv[1]) if "\"Target.closeTarget\"" in l))' "$STUB_LOG"; }
all_ids() { python3 -c 'import json,sys,urllib.request
print(" ".join(t["id"] for t in json.load(urllib.request.urlopen(sys.argv[1]+"/json"))))' "$CDP_URL"; }
probes_to() { grep -c "\"_path\": \"/devtools/page/$1\".*Runtime.evaluate\|Runtime.evaluate.*\"_path\": \"/devtools/page/$1\"" "$STUB_LOG" || true; }

export GV_TAB_REPAIR_STEP=1 GV_TAB_REPAIR_POLL_SECS=0.2 GV_TAB_REPAIR_LOAD_SECS=2
export MUTE_GV_STEP_TIMEOUT=1 MUTE_GV_TOTAL_TIMEOUT=3
run_repair() { ERR="$(GV_TAB_REPAIR_CDP_URL="$CDP_URL" timeout 20 python3 "$REPAIR" 2>&1 >/dev/null)"; RC=$?; }

echo "== R1: stuck page, the new tab loads — replaced and verified"
start_stub hang --newtab good; run_repair
check "R1 exit 0" 0 "$RC"
check "R1 only the new tab is listed" NEW1 "$(gv_pages)"
check "R1 opened in the BACKGROUND" 1 "$(grep -c '"background": true' "$STUB_LOG")"
check "R1 never activated a tab (would raise the window over the kiosk)" 0 "$(sent Target.activateTarget)"
check "R1 closed only the stuck GV page (never the decoy worker or the other site)" GV "$(closed)"
check "R1 the unrelated page and the worker are still listed" "SW OTHER NEW1" "$(all_ids)"

echo "== R2: the about:blank race — must keep polling until the URL is GV"
start_stub hang --newtab good --blank-polls 3; run_repair
check "R2 exit 0" 0 "$RC"
check "R2 probed past the three about:blank answers (3 blank + 1 GV + 1 post-swap verify)" yes "$([ "$(probes_to NEW1)" -ge 5 ] && echo yes || echo "no: $(probes_to NEW1)")"
# R2's negative control is a mutation, not a case: loosen is_gv() to "readyState is
# complete" (the hand repair's check) and R2 must fail. Recorded in the PR.

echo "== R3: the new tab is stuck too — closed, old page kept, exit 3"
start_stub hang --newtab stuck; run_repair
check "R3 exit 3 (the only restart code)" 3 "$RC"
check "R3 old GV page kept, new one closed" GV "$(gv_pages)"
check "R3 the close went to the new tab only" NEW1 "$(closed)"
check "R3 stderr says never answered" yes "$(has 'never answered' "$ERR")"

echo "== R4: the new tab lands on sign-in — closed, old page kept, exit 4"
start_stub hang --newtab signedout; run_repair
check "R4 exit 4" 4 "$RC"
check "R4 old GV page kept" GV "$(gv_pages)"
check "R4 stderr says signed-out" yes "$(has signed-out "$ERR")"

# PR #112 review B1: each of these answered from a non-GV page and was classed "stuck"
# (exit 3 = restart Chrome) by the first version.
echo "== R4b: workspace Voice landing (the real signed-out redirect) — exit 4, not a restart"
start_stub hang --newtab workspace; run_repair
check "R4b exit 4" 4 "$RC"
check "R4b old GV page kept, new tab closed" GV "$(gv_pages)"
for m in neterror blank cdperror; do
    echo "== R4-$m: the new tab answered, but not from GV — exit 5, not a restart"
    start_stub hang --newtab "$m"; run_repair
    check "R4-$m exit 5" 5 "$RC"
    check "R4-$m old GV page kept, new tab closed (no second GV page left behind)" "GV NEW1" "$(gv_pages) $(closed)"
done

echo "== R5: the new tab stops answering after the swap — exit 3, not a false REPAIRED"
start_stub hang --newtab goodthenstuck; run_repair
check "R5 exit 3" 3 "$RC"
check "R5 the old page was already closed; the new one is kept for the restart" NEW1 "$(gv_pages)"
check "R5 tried the post-swap verify more than once" yes "$([ "$(probes_to NEW1)" -ge 4 ] && echo yes || echo "no: $(probes_to NEW1)")"

echo "== R7: closing the old page fails — the diagnosis still stands"
start_stub hang --newtab good --close-fails; run_repair
check "R7 exit 0 (the new tab is verified; a vanished old target is not a failure)" 0 "$RC"
check "R7 stderr records the failed close" yes "$(has 'could not close old page' "$ERR")"

echo "== R6: Chrome down — exit 1"
stop_stub
DEAD_PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
CDP_URL="http://127.0.0.1:${DEAD_PORT}"; run_repair
check "R6 exit 1" 1 "$RC"

# ---- the wrapper's ladder, with fake mute / repair / restart ----
mkdir -p "$WORK/bin"
cat > "$WORK/bin/logger" <<EOF
#!/bin/sh
shift 2; echo "\$*" >> "$WORK/journal"
EOF
chmod +x "$WORK/bin/logger"
printf 'import os,sys\nopen(os.environ["CALLS"],"a").write("repair\\n")\nsys.exit(int(os.environ["FAKE_REPAIR_RC"]))\n' > "$WORK/fake-repair.py"
printf 'import os,sys\nsys.exit(int(os.environ["FAKE_MUTE_RC"]))\n' > "$WORK/fake-mute.py"

STATE="$WORK/state"
tick() { # tick MUTE_RC [REPAIR_RC]
    : > "$WORK/journal"
    PATH="$WORK/bin:$PATH" GV_COOKIE_REFRESH_URL="http://127.0.0.1:${DEAD_PORT}/x" GV_REFRESH_CURL_MAX=1 \
      MUTE_GV_SCRIPT="$WORK/fake-mute.py" FAKE_MUTE_RC="$1" \
      GV_TAB_REPAIR_SCRIPT="$WORK/fake-repair.py" FAKE_REPAIR_RC="${2:-0}" CALLS="$WORK/calls" \
      GV_TAB_REPAIR_STATE_DIR="$STATE" GV_BRIDGE_RESTART_CMD="echo restart >> '$WORK/calls'" \
      GV_TAB_REPAIR_COOLDOWN="${COOLDOWN:-21600}" GV_TAB_REPAIR_MIN_GAP="${MIN_GAP:-0}" \
      GV_RELOGIN_LOCK_FILE="$WORK/relogin.lock" \
      timeout 30 bash "$REFRESH"; TICK_RC=$?
    JOURNAL="$(cat "$WORK/journal")"
}
calls() { cat "$WORK/calls" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
reset() { rm -rf "$STATE" "$WORK/calls"; }

echo "== W1: three consecutive stuck ticks trigger exactly one repair"
reset
tick 3; tick 3
check "W1 no repair after two strikes" "" "$(calls)"
tick 3
check "W1 repair on the third" repair "$(calls)"
check "W1 journal says REPAIRED" yes "$(has 'tab-repair: REPAIRED' "$JOURNAL")"
check "W1 strikes reset" 0 "$(cat "$STATE/strikes")"
check "W1 wrapper still exits 0" 0 "$TICK_RC"

echo "== W2: a successful mute clears the strikes; Chrome-down (1) is neutral"
reset
tick 3; tick 3; tick 0; tick 3; tick 3
check "W2 the success in the middle reset the count" "" "$(calls)"
reset
tick 3; tick 3; tick 1
check "W2 exit 1 neither counts nor resets" 2 "$(cat "$STATE/strikes")"
tick 3
check "W2 ...so the next strike repairs" repair "$(calls)"

echo "== W3: no GV page (4) and a killed mute (124) count as strikes"
reset
tick 4; tick 124; tick 4
check "W3 repair" repair "$(calls)"

echo "== W4: cooldown — a second stuck episode within 6 h does not repair again"
reset
tick 3; tick 3; tick 3; tick 3; tick 3; tick 3
check "W4 one repair only" repair "$(calls)"
check "W4 journal explains the wait" yes "$(has cooldown "$JOURNAL")"
echo "== W4b: ...and repairs again once the cooldown has passed"
COOLDOWN=0 tick 3
check "W4b second repair" "repair repair" "$(calls)"

echo "== W5: a failed repair is stamped too, so it is not retried every tick"
reset
tick 3; tick 3; tick 3 1; tick 3 1
check "W5 one attempt" repair "$(calls)"

echo "== W6: new tab stuck too (repair 3) -> restart Chrome"
reset
tick 3; tick 3; tick 3 3
check "W6 repair then restart" "repair restart" "$(calls)"
check "W6 journal says RESTARTING" yes "$(has RESTARTING "$JOURNAL")"

echo "== W7: signed out (repair 4) -> NO restart"
reset
tick 3; tick 3; tick 3 4
check "W7 repair only, no restart" repair "$(calls)"
check "W7 journal says SIGNED OUT" yes "$(has 'SIGNED OUT' "$JOURNAL")"

echo "== W7b: unexpected page (repair 5) -> NO restart"
reset
tick 3; tick 3; tick 3 5
check "W7b repair only, no restart" repair "$(calls)"
check "W7b journal says not restarting" yes "$(has 'not restarting (renderers work)' "$JOURNAL")"

echo "== W8: lock held by another run -> skipped, nothing counted"
reset; mkdir -p "$STATE"
# Held in THIS shell and released explicitly: a backgrounded `flock; sleep` holder leaves
# the sleep holding the lock after `kill` (it inherits the fd), which bled into later cases.
exec 6>>"$STATE/lock"; flock 6
tick 3; tick 3; tick 3
exec 6>&-
check "W8 no repair while locked" "" "$(calls)"
check "W8 journal says skipped" yes "$(has 'holds the lock' "$JOURNAL")"

echo "== W9: gv-auto-relogin holds its lock -> no repair under it, no cooldown spent; repairs once it is free"
reset
exec 6>>"$WORK/relogin.lock"; flock 6
tick 3; tick 3; tick 3
check "W9 no repair while relogin runs" "" "$(calls)"
check "W9 journal names relogin" yes "$(has 'gv-auto-relogin is running' "$JOURNAL")"
check "W9 cooldown not stamped" no "$([ -e "$STATE/last-repair" ] && echo yes || echo no)"
exec 6>&-
tick 3
check "W9 repairs on the first tick after relogin finishes" repair "$(calls)"

echo "== W10: strikes closer together than MIN_GAP count once (cron + service in one tick)"
reset
MIN_GAP=600 tick 3; MIN_GAP=600 tick 3; MIN_GAP=600 tick 3
check "W10 three runs in one window = one strike" 1 "$(cat "$STATE/strikes")"
check "W10 no repair" "" "$(calls)"

echo "== W11: corrupt and odd state files"
reset; mkdir -p "$STATE"; echo 08 > "$STATE/strikes"; tick 3
check "W11 '08' is eight, not an arithmetic error: repairs" repair "$(calls)"
reset; mkdir -p "$STATE"; echo 2 > "$STATE/strikes"; echo 09 > "$STATE/last-repair"; tick 3
check "W11 last-repair '09' is an old stamp, not a silent skip" repair "$(calls)"
reset; mkdir -p "$STATE"; echo 2 > "$STATE/strikes"; echo $(( $(date +%s) + 86400 )) > "$STATE/last-repair"; tick 3
check "W11 a stamp in the future (clock jump) counts as expired" repair "$(calls)"
reset; mkdir -p "$STATE"; echo garbage > "$STATE/strikes"; tick 3
check "W11 garbage strikes read as 0" 1 "$(cat "$STATE/strikes")"
reset; mkdir -p "$STATE"; echo 99999999999999999999999 > "$STATE/strikes"; tick 3
check "W11 an overlong number reads as 0, not a wrapped one" 1 "$(cat "$STATE/strikes")"

echo "== W12: the DEFAULT restart path: systemctl --user with cron's missing XDG_RUNTIME_DIR filled in"
reset; mkdir -p "$STATE"; echo 2 > "$STATE/strikes"
mkdir -p "$WORK/sysbin"
cat > "$WORK/sysbin/systemctl" <<EOF
#!/bin/sh
echo "XDG=\${XDG_RUNTIME_DIR:-unset} \$*" >> "$WORK/systemctl.calls"
EOF
chmod +x "$WORK/sysbin/systemctl"
: > "$WORK/journal"
env -u XDG_RUNTIME_DIR -u GV_BRIDGE_RESTART_CMD PATH="$WORK/sysbin:$WORK/bin:$PATH" \
  GV_COOKIE_REFRESH_URL="http://127.0.0.1:${DEAD_PORT}/x" GV_REFRESH_CURL_MAX=1 \
  MUTE_GV_SCRIPT="$WORK/fake-mute.py" FAKE_MUTE_RC=3 \
  GV_TAB_REPAIR_SCRIPT="$WORK/fake-repair.py" FAKE_REPAIR_RC=3 CALLS="$WORK/calls" \
  GV_TAB_REPAIR_STATE_DIR="$STATE" GV_TAB_REPAIR_MIN_GAP=0 GV_RELOGIN_LOCK_FILE="$WORK/relogin.lock" \
  timeout 30 bash "$REFRESH"
check "W12 systemctl called with the user's runtime dir" "XDG=/run/user/$(id -u) --user start --no-block gv-bridge-restart.service" "$(cat "$WORK/systemctl.calls" 2>/dev/null)"
check "W12 journal says restart requested" yes "$(has 'bridge restart requested' "$(cat "$WORK/journal")")"

echo "== E2E: real mute + real repair against a stuck page, then the next tick mutes"
reset
start_stub hang --newtab good
e2e() {
    : > "$WORK/journal"
    PATH="$WORK/bin:$PATH" GV_COOKIE_REFRESH_URL="http://127.0.0.1:${DEAD_PORT}/x" GV_REFRESH_CURL_MAX=1 \
      MUTE_GV_CDP_URL="$CDP_URL" GV_TAB_REPAIR_CDP_URL="$CDP_URL" GV_TAB_REPAIR_STRIKES=1 \
      GV_TAB_REPAIR_STATE_DIR="$STATE" GV_BRIDGE_RESTART_CMD="echo restart >> '$WORK/calls'" \
      GV_TAB_REPAIR_MIN_GAP=0 GV_RELOGIN_LOCK_FILE="$WORK/relogin.lock" \
      timeout 40 bash "$REFRESH"
    JOURNAL="$(cat "$WORK/journal")"
}
e2e
check "E2E tick 1: mute FAILED (exit 3)" yes "$(has 'Browser mute FAILED (exit 3)' "$JOURNAL")"
check "E2E tick 1: REPAIRED" yes "$(has 'tab-repair: REPAIRED' "$JOURNAL")"
check "E2E stuck page gone, new one listed" NEW1 "$(gv_pages)"
check "E2E no restart" "" "$(calls)"
e2e
check "E2E tick 2: Browser muted" yes "$(has 'Browser muted' "$JOURNAL")"
check "E2E tick 2: no further repair" no "$(case "$JOURNAL" in *tab-repair*) echo yes ;; *) echo no ;; esac)"
stop_stub

echo
if [ "$fail" -eq 0 ]; then echo "ALL ${cases} CHECKS PASSED"; else echo "FAILURES (of ${cases} checks)"; fi
exit "$fail"

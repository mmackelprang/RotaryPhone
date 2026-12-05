#!/usr/bin/env bash
# End-to-end harness for the GV cookie-refresh cron scripts: mute-gv-browser.py,
# refresh-gv-cookies.sh and install-gv-cookie-refresh.sh (+ the drift "cookies" group).
# No box, no Chrome, loopback only, ephemeral ports.
#
# The defect (docs/prompts/2026-12-03-radioconsole-mute-gv-browser-process-leak.md):
# the box-only mute script awaited ws.recv() with no timeout, so a CDP tab that
# accepted the websocket and never answered held the process forever, and the */20
# cron added one per tick: 88 processes, about 1 GB of swap.
#
# Case N is the NEGATIVE CONTROL: the pre-fix script's control flow, verbatim from
# the box except for its URL and a trivial expression (the hang does not depend on
# the expression), against the same "hang" stub MUST still be blocked when `timeout`
# kills it. If N ever passes for the wrong reason, the stub no longer reproduces
# the defect and every "exits in time" case below proves nothing.
#
# Assertions read exit codes, wall-clock time, and what the stub RECEIVED, never
# the script's own claims.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DEPLOY="${HERE}/.."
MUTE="${DEPLOY}/mute-gv-browser.py"
REFRESH="${DEPLOY}/refresh-gv-cookies.sh"

WORK="$(mktemp -d)"
STUB_PID=""
stop_stub() { [ -n "$STUB_PID" ] && { kill "$STUB_PID" 2>/dev/null; wait "$STUB_PID" 2>/dev/null; }; STUB_PID=""; }
cleanup() { stop_stub; rm -rf "$WORK"; }
trap cleanup EXIT

fail=0; cases=0
check() { # check NAME EXPECTED ACTUAL
    cases=$((cases + 1))
    if [ "$2" = "$3" ]; then printf '  PASS %s\n' "$1"
    else printf '  FAIL %s: expected [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi
}
check_le() { # check_le NAME MAX ACTUAL
    cases=$((cases + 1))
    if [ "$3" -le "$2" ]; then printf '  PASS %s (%ss <= %ss)\n' "$1" "$3" "$2"
    else printf '  FAIL %s: took %ss, limit %ss\n' "$1" "$3" "$2"; fail=1; fi
}

STUB_LOG="$WORK/stub.jsonl"
start_stub() { # start_stub MODE  -> sets CDP_URL
    stop_stub; rm -f "$WORK/ports" "$STUB_LOG"; : > "$STUB_LOG"
    python3 "$HERE/mute-gv-cdp-stub.py" --mode "$1" --ports-file "$WORK/ports" --log "$STUB_LOG" 2>"$WORK/stub.err" &
    STUB_PID=$!
    for _ in $(seq 1 50); do [ -s "$WORK/ports" ] && break; sleep 0.1; done
    [ -s "$WORK/ports" ] || { echo "stub failed to start:"; cat "$WORK/stub.err"; exit 2; }
    CDP_URL="http://127.0.0.1:$(cut -d' ' -f1 "$WORK/ports")"
}

# Tight bounds so the suite stays fast; the shipped defaults are 5 / 15 / 20.
export MUTE_GV_STEP_TIMEOUT=1 MUTE_GV_TOTAL_TIMEOUT=3

run_mute() { # run_mute -> sets RC, ELAPSED, ERR
    local t0=$SECONDS
    ERR="$(MUTE_GV_CDP_URL="$CDP_URL" timeout 10 python3 "$MUTE" 2>&1 >/dev/null)"; RC=$?
    ELAPSED=$((SECONDS - t0))
}
received_evaluates() { grep -c '"Runtime.evaluate"' "$STUB_LOG" 2>/dev/null || true; }

echo "== N: negative control — the pre-fix script hangs on a silent tab"
start_stub hang
cat > "$WORK/pre-fix.py" <<EOF
import json, asyncio, websockets, urllib.request
async def mute():
    try:
        tabs = json.loads(urllib.request.urlopen("${CDP_URL}/json").read())
        for t in tabs:
            if "voice.google.com" in t.get("url", ""):
                async with websockets.connect(t["webSocketDebuggerUrl"], max_size=5000000) as ws:
                    await ws.send(json.dumps({"id":1,"method":"Runtime.evaluate","params":{"expression":"1"}}))
                    await ws.recv()
    except Exception:
        pass
asyncio.run(mute())
EOF
timeout 3 python3 "$WORK/pre-fix.py"; rc=$?
check "N  pre-fix script still blocked when killed (timeout exit)" 124 "$rc"
check "N  ...and the GV page did receive its request" 1 "$(grep -c '"_path": "/devtools/page/GV"' "$STUB_LOG")"

echo "== A: hang — fixed script gives up"
start_stub hang; run_mute
check    "A  exit 3 (unresponsive)" 3 "$RC"
check_le "A  bounded" 3 "$ELAPSED"
check    "A  the request was sent" 1 "$(received_evaluates)"
case "$ERR" in *TimeoutError*) r=named ;; *) r="$ERR" ;; esac
check    "A  stderr names the timeout" named "$r"

echo "== B: reply — healthy tab is muted"
start_stub reply; run_mute
check "B  exit 0" 0 "$RC"
check "B  exactly one Runtime.evaluate" 1 "$(received_evaluates)"
check "B  ...sent to the GV page, not the GV service worker" 1 "$(grep -c '"_path": "/devtools/page/GV"' "$STUB_LOG")"
check "B  it carries the mute expression" 1 "$(grep -c 'HTMLAudioElement.prototype.play' "$STUB_LOG")"

echo "== C: events before the reply"
start_stub events; run_mute
check "C  exit 0 (events skipped, id 1 found)" 0 "$RC"

echo "== D: CDP error reply"
start_stub error; run_mute
check "D  exit 1 (an answer, not a stuck page)" 1 "$RC"

echo "== D2: the page threw (exceptionDetails)"
start_stub exception; run_mute
check "D2 exit 1 (an answer, not a stuck page)" 1 "$RC"
case "$ERR" in *exceptionDetails*) r=named ;; *) r="$ERR" ;; esac
check "D2 stderr carries the page's exception" named "$r"

echo "== A2: events forever, never a reply — only the OVERALL bound ends it"
start_stub flood; run_mute
check    "A2 exit 3 (unresponsive)" 3 "$RC"
check_le "A2 bounded by TOTAL" 5 "$ELAPSED"
case "$ERR" in *"gave up after 3s overall"*) r=named ;; *) r="$ERR" ;; esac
check    "A2 stderr says the overall bound fired" named "$r"

echo "== E: handshake never completes"
start_stub silent; run_mute
check    "E  exit 3 (unresponsive)" 3 "$RC"
check_le "E  bounded" 3 "$ELAPSED"

echo "== F: no GV tab"
start_stub notab; run_mute
check "F  exit 4 (no GV page)" 4 "$RC"
check "F  nothing sent" 0 "$(received_evaluates)"

echo "== G: CDP down"
stop_stub
DEAD_PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
CDP_URL="http://127.0.0.1:${DEAD_PORT}"; run_mute
check    "G  exit 1 (Chrome down is not a stuck page)" 1 "$RC"
check_le "G  bounded" 2 "$ELAPSED"

# ---- the page script must survive running twice in one page load ----
# Every 20 minutes into the same page. Runtime.evaluate runs a classic script in the
# global scope, so a top-level const/let from run 1 makes run 2 an early SyntaxError.
# The negative control is the pre-fix expression, which must fail on run 2.
echo "== S: MUTE_JS is idempotent (node vm)"
if command -v node >/dev/null 2>&1; then
    python3 - "$MUTE" > "$WORK/mute.js" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("m", sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m); sys.stdout.write(m.MUTE_JS)
PY
    cat > "$WORK/pre-fix.js" <<'JS'
document.querySelectorAll("audio,video").forEach(e=>{e.muted=true;e.volume=0;e.pause()});
const O=window.Audio;window.Audio=function(...a){const x=new O(...a);x.muted=true;x.volume=0;return x};
window.Audio.prototype=O.prototype;
HTMLAudioElement.prototype.play=function(){this.muted=true;this.volume=0;return Promise.resolve()};
"ok"
JS
    cat > "$WORK/twice.js" <<'JS'
const vm = require("vm"), fs = require("fs");
const src = fs.readFileSync(process.argv[2], "utf8");
const el = { muted: false, volume: 1, paused: false, pause() { this.paused = true; } };
function HTMLAudioElement() {}
const ctx = { document: { querySelectorAll: () => [el] }, Audio: function Audio() {}, HTMLAudioElement };
ctx.window = ctx; vm.createContext(ctx);
const out = [];
try {
  out.push(vm.runInContext(src, ctx)); const a1 = ctx.Audio;
  el.muted = false; el.paused = false;
  out.push(vm.runInContext(src, ctx));
  out.push(ctx.Audio === a1 ? "not-stacked" : "stacked");
  out.push(el.muted && el.paused ? "resweep" : "no-resweep");
} catch (e) { out.push("threw:" + e.name); }
console.log(out.join(" "));
JS
    check "S  fixed JS: twice, wrappers not stacked, elements re-muted" "ok ok not-stacked resweep" "$(node "$WORK/twice.js" "$WORK/mute.js")"
    check "S  negative control: pre-fix JS throws on run 2" "ok threw:SyntaxError" "$(node "$WORK/twice.js" "$WORK/pre-fix.js")"
else
    echo "  SKIP S: node not installed — MUTE_JS idempotence NOT checked"
fi

# ---- refresh-gv-cookies.sh: the outer guard, and honest logging ----
mkdir -p "$WORK/bin"
cat > "$WORK/bin/logger" <<EOF
#!/bin/sh
echo "\$*" >> "$WORK/logger.txt"
EOF
chmod +x "$WORK/bin/logger"
run_refresh() { # run_refresh MUTE_SCRIPT -> RC, ELAPSED, LOGGED
    : > "$WORK/logger.txt"
    local t0=$SECONDS
    PATH="$WORK/bin:$PATH" GV_TAB_REPAIR_STATE_DIR="$WORK/state" GV_TAB_REPAIR_STRIKES=99 GV_RELOGIN_LOCK_FILE="$WORK/relogin.lock" GV_TAB_REPAIR_SCRIPT=/nonexistent GV_BRIDGE_RESTART_CMD=false GV_COOKIE_REFRESH_URL="http://127.0.0.1:${DEAD_PORT}/x" \
        GV_REFRESH_CURL_MAX=2 MUTE_GV_HARD_LIMIT=1 MUTE_GV_SCRIPT="$1" MUTE_GV_CDP_URL="$CDP_URL" \
        timeout 15 bash "$REFRESH"; RC=$?
    ELAPSED=$((SECONDS - t0)); LOGGED="$(cat "$WORK/logger.txt")"
}

echo "== H: wrapper kills a mute script that never returns"
printf 'import time\ntime.sleep(300)\n' > "$WORK/sleeper.py"
run_refresh "$WORK/sleeper.py"
check    "H  wrapper exits 0" 0 "$RC"
check_le "H  bounded by MUTE_GV_HARD_LIMIT" 4 "$ELAPSED"
check    "H  no sleeper survives" 0 "$(pgrep -fc "$WORK/sleeper.py" || true)"
case "$LOGGED" in *"Browser mute KILLED after 1s"*) r=yes ;; *) r="$LOGGED" ;; esac
check    "H  logs KILLED" yes "$r"
case "$LOGGED" in *"FAILED (curl exit 7)"*) r=yes ;; *) r="$LOGGED" ;; esac
check    "H  logs the refresh failure with curl's exit" yes "$r"

echo "== I: wrapper does not claim a mute that failed"
start_stub notab; run_refresh "$MUTE"
case "$LOGGED" in *"Browser muted"*) r=claimed ;; *"Browser mute FAILED (exit 4)"*) r=honest ;; *) r="$LOGGED" ;; esac
check "I  logs FAILED, not 'Browser muted'" honest "$r"

echo "== J: wrapper logs a real mute"
start_stub reply; run_refresh "$MUTE"
case "$LOGGED" in *"Browser muted"*) r=yes ;; *) r="$LOGGED" ;; esac
check "J  logs 'Browser muted'" yes "$r"
stop_stub

# ---- install-gv-cookie-refresh.sh + check-installed-drift.sh --group cookies ----
echo "== K: installer and drift group"
OPT="$WORK/opt"; mkdir -p "$OPT/deploy"
for f in refresh-gv-cookies.sh mute-gv-browser.py gv-bridge-tab-repair.py gv-bridge-page-metrics.py install-gv-cookie-refresh.sh check-installed-drift.sh; do
    cp "$DEPLOY/$f" "$OPT/deploy/"
done
( cd "$DEPLOY" && sha256sum refresh-gv-cookies.sh mute-gv-browser.py gv-bridge-tab-repair.py gv-bridge-page-metrics.py ) > "$OPT/deploy/.shipped-manifest.sha256"
printf 'old\n' > "$OPT/refresh-gv-cookies.sh"   # a pre-existing box-only copy

bash "$OPT/deploy/check-installed-drift.sh" --group cookies --ship-dir "$OPT/deploy" >/dev/null
check "K  drift before install = 1 (installed differs)" 1 $?

bash "$OPT/deploy/install-gv-cookie-refresh.sh" >/dev/null; check "K  installer exit 0" 0 $?
cmp -s "$OPT/refresh-gv-cookies.sh" "$DEPLOY/refresh-gv-cookies.sh"; check "K  wrapper installed" 0 $?
cmp -s "$OPT/mute-gv-browser.py"    "$DEPLOY/mute-gv-browser.py";    check "K  mute installed" 0 $?
cmp -s "$OPT/gv-bridge-page-metrics.py" "$DEPLOY/gv-bridge-page-metrics.py"; check "K  page metrics installed" 0 $?
check "K  wrapper executable" 755 "$(stat -c %a "$OPT/refresh-gv-cookies.sh")"
check "K  old copy backed up" old "$(cat "$OPT/refresh-gv-cookies.sh.bak" 2>/dev/null)"
check "K  no .new left behind" 0 "$(ls "$OPT"/*.new 2>/dev/null | wc -l)"

bash "$OPT/deploy/check-installed-drift.sh" --group cookies --ship-dir "$OPT/deploy" >/dev/null
check "K  drift after install = 0" 0 $?
echo '# tamper' >> "$OPT/mute-gv-browser.py"
bash "$OPT/deploy/check-installed-drift.sh" --group cookies --ship-dir "$OPT/deploy" >/dev/null
check "K  drift after tamper = 1" 1 $?

rm "$OPT/deploy/mute-gv-browser.py"; cp "$OPT/mute-gv-browser.py" "$WORK/before"
bash "$OPT/deploy/install-gv-cookie-refresh.sh" >/dev/null 2>&1
check "K  installer refuses a half-shipped pair" 1 $?
cmp -s "$OPT/mute-gv-browser.py" "$WORK/before"; check "K  ...and touched nothing" 0 $?

echo
if [ "$fail" -eq 0 ]; then echo "ALL ${cases} CHECKS PASSED"; else echo "FAILURES (of ${cases} checks)"; fi
exit "$fail"

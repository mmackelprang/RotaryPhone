#!/usr/bin/env bash
# =============================================================================
# Report the INSTALLED state of the box's user-level tooling — conditionally.
#
#   check-installed-drift.sh --group alarm  [--manifest FILE] [--ship-dir DIR]
#   check-installed-drift.sh --group bridge [--manifest FILE] [--ship-dir DIR]
#   check-installed-drift.sh --group relogin [--manifest FILE] [--ship-dir DIR]
#   check-installed-drift.sh --group cookies [--manifest FILE] [--ship-dir DIR]
#
# Exit: 0 = every file in the group matches end to end
#       1 = DRIFT — at least one link of the chain differs
#       2 = CANNOT DETERMINE — a file or the manifest is missing/unreadable
#
# THREE LINKS, NOT TWO. The chain is:
#
#     repo (expected digest, computed on the deploying machine)
#       -> shipped   (/opt/rotary-phone/deploy/...)
#         -> installed (~/bin/..., ~/.config/systemd/user/..., and for the
#            cookies group the PARENT of the ship dir: /opt/rotary-phone/)
#
# Comparing only shipped-vs-installed is a check that RUNS, PASSES, and answers
# a different question. It would report "the two copies match" and be read as
# "the box has the current file" — and on a deploy whose transfer silently did
# nothing, two stale copies MATCH. The repo end of the chain is therefore
# computed on the deploying machine and carried here in a manifest.
# See docs/archive/gv-auth/gv-session-alarm.md §0.9 and §0.10.
#
# ⚠ ABSENCE IS NOT SUCCESS. Every "cannot read" path exits 2 and says so. A
# check that goes quiet when its subject is missing is the defect this repo
# corrected in the deploy gate on 2026-09-09: test for PRESENCE, not absence.
#
# ⚠ THE SILENT PATH IS DELIBERATELY QUIET BUT NOT SILENT. One short line on
# success, so "the check ran and found nothing" is distinguishable from "the
# check did not run". The ⚠ marker and the ACTION text appear ONLY on drift.
# A warning that fires on a healthy deploy is not a warning; it is noise with an
# alarming shape, and it trains the operator to scroll past the one run where it
# means something.
# =============================================================================
set -uo pipefail

GROUP=""
SHIP_DIR="/opt/rotary-phone/deploy"
MANIFEST=""

# ⚠ `shift 2` with only ONE argument left shifts NOTHING and returns non-zero. `set -e`
# is deliberately off in this script, so the loop would spin forever on a trailing
# `--group` with no value — and run over ssh from the deploy that hangs the deploy
# indefinitely with no output. The worst possible shape for a script whose whole thesis
# is "absence is not success". Each option therefore REQUIRES its value explicitly.
# Found in pre-merge review 2026-09-09; reproduced as `timeout 8 … --group` -> exit 124.
need_value() {
    [ $# -ge 2 ] || { echo "⚠ [drift-check] $1 requires a value" >&2; exit 2; }
}
while [ $# -gt 0 ]; do
    case "$1" in
        --group)    need_value "$@"; GROUP="$2";    shift 2 ;;
        --ship-dir) need_value "$@"; SHIP_DIR="$2"; shift 2 ;;
        --manifest) need_value "$@"; MANIFEST="$2"; shift 2 ;;
        -h|--help)  sed -n '2,35p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

: "${MANIFEST:=${SHIP_DIR}/.shipped-manifest.sha256}"

# group -> "shipped-relative-path|installed-absolute-path" pairs
# OPTIONAL pairs are files the repo may legitimately not contain yet. Absent at ALL THREE
# links, one is reported in a single line and does not count as drift; present at ANY
# link, it is checked exactly like a required one.
OPTIONAL=()
case "$GROUP" in
  alarm)
    PAIRS=(
      "gv-session-alarm.sh|${HOME}/bin/gv-session-alarm.sh"
      "systemd/gv-session-alarm.service|${HOME}/.config/systemd/user/gv-session-alarm.service"
      "systemd/gv-session-alarm.timer|${HOME}/.config/systemd/user/gv-session-alarm.timer"
    ) ;;
  bridge)
    PAIRS=(
      "gv-bridge-ensure.sh|${HOME}/bin/gv-bridge-ensure.sh"
      "gv-bridge-restart.sh|${HOME}/bin/gv-bridge-restart.sh"
      "gv-keyring-unlock.py|${HOME}/bin/gv-keyring-unlock.py"
      "gnome-extension/gv-bridge-behind@rotaryphone/metadata.json|${HOME}/.local/share/gnome-shell/extensions/gv-bridge-behind@rotaryphone/metadata.json"
      "gnome-extension/gv-bridge-behind@rotaryphone/extension.js|${HOME}/.local/share/gnome-shell/extensions/gv-bridge-behind@rotaryphone/extension.js"
    ) ;;
  relogin)
    PAIRS=(
      "gv-auto-relogin.sh|${HOME}/bin/gv-auto-relogin.sh"
      "gv-auto-relogin-breaker.sh|${HOME}/bin/gv-auto-relogin-breaker.sh"
      "gv-cdp.py|${HOME}/bin/gv-cdp.py"
      "systemd/gv-auto-relogin.service|${HOME}/.config/systemd/user/gv-auto-relogin.service"
      "systemd/gv-auto-relogin.timer|${HOME}/.config/systemd/user/gv-auto-relogin.timer"
    )
    # ⚠ The sign-in driver is OWNER-WRITTEN (docs/gv-relogin-driver-contract.md) and may
    # not exist yet. Its absence everywhere is auto-relogin's safe resting state — the
    # actuator does nothing without it — so it is reported, not failed. But a driver that
    # is INSTALLED and not shipped, or shipped and not installed, is drift like any other.
    OPTIONAL=( "gv-relogin-signin.py|${HOME}/bin/gv-relogin-signin.py" ) ;;
  cookies)
    # The */20 cookie cron and rotary-phone-cookies.service call these. Installed beside
    # the ship dir, not under ~/bin, because both callers name /opt/rotary-phone/ paths.
    COOKIE_DIR="$(dirname "$SHIP_DIR")"
    PAIRS=(
      "refresh-gv-cookies.sh|${COOKIE_DIR}/refresh-gv-cookies.sh"
      "mute-gv-browser.py|${COOKIE_DIR}/mute-gv-browser.py"
      "gv-bridge-tab-repair.py|${COOKIE_DIR}/gv-bridge-tab-repair.py"
      "gv-bridge-page-metrics.py|${COOKIE_DIR}/gv-bridge-page-metrics.py"
    ) ;;
  *) echo "--group must be 'alarm', 'bridge', 'relogin' or 'cookies'" >&2; exit 2 ;;
esac

if [ ! -r "$MANIFEST" ]; then
    echo "⚠ [drift-check] ${GROUP}: CANNOT DETERMINE — no shipped manifest at ${MANIFEST}."
    echo "    The deploy did not write one, or did not reach the box. Nothing here can be"
    echo "    stated about what is installed. ACTION: re-run the deploy and read its output."
    exit 2
fi

rc=0
# ⚠ 2 (CANNOT DETERMINE) outranks 1 (DRIFT) and must not be overwritten by a later
# file's lesser result. Plain `rc=` kept whichever failure came LAST, so a missing
# manifest entry on file 1 followed by ordinary drift on file 2 exited 1 — reporting
# the tamer of the two states. "I could not tell" is the more alarming answer, and it
# is the one this script exists to make impossible to miss.
set_rc() { [ "$1" -gt "$rc" ] && rc="$1"; return 0; }

expected_of() { awk -v f="$1" '$2 == f { print $1 }' "$MANIFEST" | head -n1; }
digest_of()   { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
stamp_of()    { date -r "$1" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "unknown"; }

matched=0
total=${#PAIRS[@]}

for pair in "${OPTIONAL[@]}"; do
    rel="${pair%%|*}"; installed="${pair##*|}"
    if [ -z "$(expected_of "$rel")" ] && [ ! -e "${SHIP_DIR}/${rel}" ] && [ ! -e "$installed" ]; then
        echo "[drift-check] ${GROUP}: ${rel} is absent from the repo, the shipped tree and ${installed} — optional, and absent everywhere (auto-relogin stays inert without it)."
    else
        PAIRS+=("$pair"); total=$((total + 1))
    fi
done

for pair in "${PAIRS[@]}"; do
    rel="${pair%%|*}"
    installed="${pair##*|}"
    shipped="${SHIP_DIR}/${rel}"

    want="$(expected_of "$rel")"
    have_ship="$(digest_of "$shipped")"
    have_inst="$(digest_of "$installed")"

    if [ -z "$want" ]; then
        echo "⚠ [drift-check] ${GROUP}: CANNOT DETERMINE — ${rel} is not in the manifest."
        echo "    ACTION: the deploy shipped a file it did not record, or recorded none. Re-deploy."
        set_rc 2; continue
    fi
    if [ -z "$have_ship" ]; then
        echo "⚠ [drift-check] ${GROUP}: ${shipped} is MISSING or unreadable on the box."
        echo "    The deploy reported success but the file is not here. ACTION: re-run the deploy;"
        echo "    a transfer that fails after the manifest is written leaves exactly this state."
        set_rc 2; continue
    fi
    if [ "$have_ship" != "$want" ]; then
        echo "⚠ [drift-check] ${GROUP}: ${rel} SHIPPED COPY IS STALE — /opt does not match the repo."
        echo "    repo    sha256 ${want}"
        echo "    shipped sha256 ${have_ship}   mtime $(stamp_of "$shipped")"
        echo "    The transfer did not land. ACTION: re-run the deploy and check the sync step."
        set_rc 1; continue
    fi
    if [ -z "$have_inst" ]; then
        echo "⚠ [drift-check] ${GROUP}: ${installed} is NOT INSTALLED."
        echo "    shipped sha256 ${have_ship}   mtime $(stamp_of "$shipped")"
        if [ "$GROUP" = "bridge" ]; then
            echo "    install-gv-bridge.sh installs this on every deploy; it refuses on a Chrome-flag mismatch."
            echo "    ACTION: bash ${SHIP_DIR}/install-gv-bridge.sh  (review any flag diff; --skip-flag-check accepts it)."
        elif [ "$GROUP" = "relogin" ]; then
            echo "    ACTION: bash ${SHIP_DIR}/install-gv-auto-relogin.sh"
        elif [ "$GROUP" = "cookies" ]; then
            echo "    ACTION: bash ${SHIP_DIR}/install-gv-cookie-refresh.sh"
        else
            echo "    ACTION: bash ${SHIP_DIR}/install-gv-session-alarm.sh"
        fi
        set_rc 1; continue
    fi
    if [ "$have_inst" != "$have_ship" ]; then
        echo "⚠ [drift-check] ${GROUP}: ${installed} DIFFERS from the shipped copy."
        echo "    installed sha256 ${have_inst}   mtime $(stamp_of "$installed")"
        echo "    shipped   sha256 ${have_ship}   mtime $(stamp_of "$shipped")"
        echo "    The box is executing an older file than the one this deploy shipped."
        if [ "$GROUP" = "bridge" ]; then
            echo "    ACTION: bash ${SHIP_DIR}/install-gv-bridge.sh  (review any flag diff; --skip-flag-check accepts it)."
        elif [ "$GROUP" = "relogin" ]; then
            echo "    ACTION: bash ${SHIP_DIR}/install-gv-auto-relogin.sh"
        elif [ "$GROUP" = "cookies" ]; then
            echo "    ACTION: bash ${SHIP_DIR}/install-gv-cookie-refresh.sh"
        else
            echo "    ACTION: bash ${SHIP_DIR}/install-gv-session-alarm.sh"
        fi
        set_rc 1; continue
    fi
    matched=$((matched + 1))
done

if [ "$rc" -eq 0 ]; then
    echo "[drift-check] ${GROUP}: ${matched}/${total} installed files match repo → shipped → installed."
fi
exit "$rc"

#!/usr/bin/env bash
# =============================================================================
# Install the GV cookie-refresh cron scripts from the shipped deploy/ tree:
#
#   deploy/refresh-gv-cookies.sh -> /opt/rotary-phone/refresh-gv-cookies.sh
#   deploy/mute-gv-browser.py    -> /opt/rotary-phone/mute-gv-browser.py
#   deploy/gv-bridge-tab-repair.py -> /opt/rotary-phone/gv-bridge-tab-repair.py
#   deploy/gv-bridge-page-metrics.py -> /opt/rotary-phone/gv-bridge-page-metrics.py
#
#   bash /opt/rotary-phone/deploy/install-gv-cookie-refresh.sh
#
# The destination is the PARENT of this script's directory, so the box's
# /opt/rotary-phone/deploy/ installs into /opt/rotary-phone/, and a test tree
# installs into itself.
#
# WHY THE INSTALLED PATHS DID NOT MOVE
# ------------------------------------
# The crontab line and /etc/systemd/system/rotary-phone-cookies.service both name
# /opt/rotary-phone/refresh-gv-cookies.sh. Pointing them at deploy/ would mean
# editing a user crontab and a sudo-owned system unit from a deploy; copying two
# files does not. It also repairs a known hazard: the rsync branch of
# Deploy-ToLinux.ps1 runs --delete and would remove both files, and this installer
# runs after that sync on every deploy, so they come back.
#
# Deliberately NOT done here: stopping or reaping running copies of the old
# script. That cleanup is a one-time step, recorded in the PR, not a deploy step.
# =============================================================================
set -euo pipefail

for arg in "$@"; do
    case "$arg" in
        -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_DIR="$(dirname "$DEPLOY_DIR")"

log()  { echo "[gv-cookie-refresh] $1"; }
fail() { echo "[gv-cookie-refresh] ERROR: $1" >&2; exit 1; }

# Replace by ATOMIC RENAME, never by writing the live path: cron fires every 20
# minutes and rotary-phone-cookies.service can fire at any time, and a run that
# reads a half-written script stops early, silently. Same reasoning, and the same
# deliberate duplication, as install_atomic() in install-gv-session-alarm.sh.
install_atomic() {
    local src="$1" dest="$2" mode="$3"
    if ! install -m "$mode" "$src" "${dest}.new"; then rm -f "${dest}.new"; return 1; fi
    if ! mv -f "${dest}.new" "$dest";            then rm -f "${dest}.new"; return 1; fi
}

backup_if_changed() {
    local src="$1" dest="$2"
    if [ -f "$dest" ] && ! cmp -s "$src" "$dest"; then
        cp -p "$dest" "${dest}.bak"
        log "Backed up existing $(basename "$dest") -> $(basename "$dest").bak"
    fi
}

install_one() {
    local name="$1"
    local src="${DEPLOY_DIR}/${name}" dest="${TARGET_DIR}/${name}"
    [ -f "$src" ] || fail "missing ${src}: the deploy did not ship it. NOT installing half of the pair."
    backup_if_changed "$src" "$dest"
    install_atomic "$src" "$dest" 755 || fail "could not install ${dest}"
    log "installed ${dest}"
}

# All present before any is touched: the wrapper calls the other two by path, and
# they are meant to move together. The wrapper goes LAST, so it never runs beside
# helpers older than the ones it expects.
for f in refresh-gv-cookies.sh mute-gv-browser.py gv-bridge-tab-repair.py gv-bridge-page-metrics.py; do
    [ -f "${DEPLOY_DIR}/${f}" ] || fail "missing ${DEPLOY_DIR}/${f}: the deploy did not ship it. Nothing installed."
done

install_one mute-gv-browser.py
install_one gv-bridge-tab-repair.py
install_one gv-bridge-page-metrics.py
install_one refresh-gv-cookies.sh

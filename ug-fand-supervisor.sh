#!/bin/sh
# ug-fand-supervisor.sh — keeps ug-fand alive on Unraid (no systemd).
# Restarts the daemon about 2 s after any crash, BUT:
#   * exit code 2 (DMI says this is not an iDX6011, or a bad option): ug-fand
#     refused before touching the EC, so there is nothing to hand back. STOP
#     (mirrors the systemd unit's RestartPreventExitStatus=2).
#   * crashloop cap: 5 runs in a row that each lasted under 60 s -> hand the fans
#     to the firmware and STOP. A fast crashloop would otherwise hit the EC every
#     2 s; a clean firmware handoff is safer. Check the config and the log.
# Single instance: start.sh launches it under flock on /run/ug-fand.launcher.lock
# and this script inherits that lock fd, so a second supervisor cannot run.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
LOG=/var/log/ug-fand.log
BIN=/usr/local/bin/ug-fand
[ -x "$BIN" ] || BIN="$DIR/ug-fand"
# start.sh copies the release script to the rootfs, so a handoff still works if
# the flash drive drops out; fall back to the copy next to this script.
RELEASE=/usr/local/sbin/ug-fand-release.sh
[ -f "$RELEASE" ] || RELEASE="$DIR/ug-fand-release.sh"

STOP_TOMBSTONE=/run/ug-fand.stopped
RELEASE_PENDING=/run/ug-fand.release-pending

# Tombstone so the 1-min watchdog RESPECTS a deliberate STOP instead of
# relaunching into a perpetual crashloop. Cleared by a manual start.sh, and by
# /run being tmpfs at the next boot.
stop() { : > "$STOP_TOMBSTONE"; exit 0; }

handoff_and_stop() {   # $1 = reason
    echo "$(date) supervisor: $1 -> handing fans to firmware (enable=0) and stopping." >>"$LOG"
    # RETRY until the EC accepts enable=0: fans left at the last duty with
    # enable=1 is the one state we must never leave in place, so a single EC
    # handshake blip must not defeat it. We still hold the launcher lock, so the
    # watchdog stays out while we retry; the daemon is dead, so the EC lock is free.
    _rok=1; _t=0
    while [ "$_t" -lt 5 ]; do
        sh "$RELEASE" >>"$LOG" 2>&1; _rc=$?
        [ "$_rc" = 0 ] && { _rok=0; break; }
        [ "$_rc" = 4 ] && { _rok=0; echo "$(date) supervisor: not a non-Pro iDX6011, nothing to release." >>"$LOG"; break; }
        _t=$((_t + 1)); sleep 1
    done
    # Release failed: leave a marker so the watchdog keeps retrying every minute
    # (and alerts) instead of treating this as a clean STOP.
    if [ "$_rok" != 0 ]; then
        echo "$(date) supervisor: release FAILED after retries -> watchdog will retry every minute; POWER-CYCLE the NAS if it keeps failing." >>"$LOG"
        : > "$RELEASE_PENDING"
    fi
    stop
}

fails=0
while true; do
    t0=$(date +%s)
    "$BIN" >>"$LOG" 2>&1
    rc=$?
    if [ "$rc" = "2" ]; then
        echo "$(date) supervisor: ug-fand exit 2 (not an iDX6011 or bad option; it never touched the EC) -> stopping." >>"$LOG"
        stop
    fi
    # Count by RUN DURATION, not wall clock: a run that lasted >= 60 s was healthy
    # (reset); one that died in < 60 s is a crashloop tick. 5 in a row -> stop.
    if [ $(( $(date +%s) - t0 )) -ge 60 ]; then
        fails=0
    else
        fails=$((fails + 1))
    fi
    [ "$fails" -ge 5 ] && handoff_and_stop "ug-fand died $fails times in a row, each within 60 s — check /etc/ug-fand/config"
    sleep 2
done

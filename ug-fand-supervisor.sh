#!/bin/sh
# ug-fand-supervisor.sh — keeps ug-fand alive on Unraid (no systemd).
# Restarts the daemon within ~2s of any crash, BUT:
#   * exit code 2 (DMI says not an iDX6011) -> hand fans to firmware and STOP
#     (mirrors the systemd unit's RestartPreventExitStatus=2).
#   * crashloop cap: >=5 restarts within 60s -> hand fans to firmware and STOP
#     (a fast crashloop would otherwise hammer the EC every 2s; a clean
#      firmware handoff is safer than that). Check the config/log if this fires.
# Single-instance: launched by start.sh under flock on /run/ug-fand.launcher.lock
# (this script inherits that lock fd, so a second supervisor cannot run).
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
LOG=/var/log/ug-fand.log
BIN=/usr/local/bin/ug-fand
[ -x "$BIN" ] || BIN="$DIR/ug-fand"

STOP_TOMBSTONE=/run/ug-fand.stopped
RELEASE_PENDING=/run/ug-fand.release-pending

handoff_and_stop() {   # $1 = reason
    echo "$(date) supervisor: $1 -> handing fans to firmware (enable=0) and stopping." >>"$LOG"
    # RETRY the release until the EC accepts enable=0. Leaving the fans at the
    # last duty with enable=1 is the one state we must never leave in place, so a
    # single transient EC-handshake blip must not defeat it. We still hold the
    # launcher lock here, so the watchdog stays out while we retry; and the
    # crashed daemon is already dead, so /run/ug-ec.lock is free for release.
    # [ -f ] not [ -x ]: release.sh is on /boot (files there have
    # no exec bit) and is invoked with `sh`, so the exec bit is irrelevant
    # — an [ -x ] guard would SILENTLY SKIP the release.
    _rok=1; _t=0
    while [ "$_t" -lt 5 ]; do
        if [ -f "$DIR/ug-fand-release.sh" ] && sh "$DIR/ug-fand-release.sh" >>"$LOG" 2>&1; then _rok=0; break; fi
        _t=$((_t + 1)); sleep 1
    done
    # Release failed: the fans are still at the last duty with enable=1. Leave a marker so the
    # 1-min watchdog keeps retrying the release (and alerts) instead of treating this as a clean STOP.
    if [ "$_rok" != 0 ]; then
        echo "$(date) supervisor: release FAILED after retries -> watchdog will retry every minute; POWER-CYCLE the NAS if it keeps failing." >>"$LOG"
        : > "$RELEASE_PENDING"
    fi
    # Tombstone so the 1-min watchdog RESPECTS this deliberate STOP instead of
    # relaunching us into a perpetual crashloop (a bad config would otherwise get
    # restarted every minute forever, hammering the EC). Cleared on a manual
    # start.sh (human intent to start) and by /run being tmpfs at next boot.
    : > "$STOP_TOMBSTONE"
    exit 0
}

fails=0
while true; do
    t0=$(date +%s)
    "$BIN" >>"$LOG" 2>&1
    rc=$?
    [ "$rc" = "2" ] && handoff_and_stop "ug-fand exit 2 (not an iDX6011 / DMI mismatch)"
    # Count by RUN DURATION, not wall-clock: a run that lasted >=60s was healthy
    # (reset), a run that died in <60s is a crashloop tick. 5 fast deaths -> stop.
    if [ $(( $(date +%s) - t0 )) -ge 60 ]; then
        fails=0
    else
        fails=$((fails + 1))
    fi
    [ "$fails" -ge 5 ] && handoff_and_stop "ug-fand crashlooped $fails times (each <60s uptime) — check /etc/ug-fand/config"
    sleep 2
done

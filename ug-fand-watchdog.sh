#!/bin/bash
# ug-fand-watchdog.sh — second safety net. Run it as an Unraid User Script with a
# custom schedule of "* * * * *" (every minute).
#
# The supervisor is the PRIMARY restarter (~2 s). This catches the rarer case where
# the supervisor itself dies. It checks the supervisor's LOCK (not `pgrep ug-fand`),
# so it never fights a live supervisor. Before relaunching it hands the fans to the
# firmware (enable=0), so the gap of at most one minute runs on firmware auto.
# It also retries a release the supervisor could not complete, and raises an Unraid
# notification when fan control stops, is relaunched, hangs, or comes back.
set -u
LOCK=/run/ug-fand.launcher.lock
PERSIST=/boot/config/ug-fand
LOG=/var/log/ug-fand.log
STOP_TOMBSTONE=/run/ug-fand.stopped
RELEASE_PENDING=/run/ug-fand.release-pending
NOTIFIED=/run/ug-fand.notified           # one line per alert already sent (tmpfs; start.sh clears it)
RELAUNCHED=/run/ug-fand.relaunch-notified   # mtime = last "relaunched" alert
STATUS=/run/ug-fand/status               # the daemon rewrites it every few seconds
STALE_S=180
NOTIFY=/usr/local/emhttp/webGui/scripts/notify

notify() {   # $1 = normal|warning|alert, $2 = subject, $3 = description
    [ -x "$NOTIFY" ] && "$NOTIFY" -e "ug-fand" -i "$1" -s "$2" -d "$3" >/dev/null 2>&1
    echo "$(date) watchdog: [$1] $2: $3" >>"$LOG"
}
once() {     # $1 = marker, then the notify args: one notification per marker until it is cleared
    grep -qxF "$1" "$NOTIFIED" 2>/dev/null && return 0
    echo "$1" >>"$NOTIFIED"
    shift; notify "$@"
}
clear_key() { [ -f "$NOTIFIED" ] && sed -i "/^$1\$/d" "$NOTIFIED"; return 0; }
supervisor_dead() { flock -n "$LOCK" true 2>/dev/null; }
# Release while HOLDING the launcher lock, so a start.sh arriving in the middle cannot
# bring up a daemon while enable=0 is being written. rc 99 = a supervisor took the lock.
# [ -f ] not [ -x ]: files on /boot have no exec bit; the script is run with `sh`.
release_locked() { [ -f "$PERSIST/ug-fand-release.sh" ] && flock -n -E 99 "$LOCK" sh "$PERSIST/ug-fand-release.sh" >>"$LOG" 2>&1; }

# The supervisor stopped but could not hand the fans to the firmware (enable=1 at
# the last duty). Retry every minute until the EC accepts it.
if [ -f "$RELEASE_PENDING" ] && supervisor_dead; then
    release_locked; rc=$?
    if [ "$rc" = 99 ]; then
        exit 0      # a supervisor took the lock: the daemon is back in control
    elif [ "$rc" = 0 ]; then
        rm -f "$RELEASE_PENDING"
        clear_key release-failed
        notify normal "Fans back on firmware" "The retried release worked: the firmware controls the fans."
    else
        once release-failed alert "Fans stuck" \
            "ug-fand stopped without handing the fans to the firmware; they will not speed up. Retrying every minute. If this persists, power-cycle the NAS."
    fi
fi

# The supervisor STOPPED on purpose (exit 2 = not an iDX6011, or the crashloop cap)
# and left this tombstone: respect it, or we would crashloop once a minute forever.
# A manual start.sh clears it; /run is tmpfs, so a reboot clears it too.
if [ -f "$STOP_TOMBSTONE" ]; then
    [ -f "$RELEASE_PENDING" ] || once stopped warning "ug-fand stopped" \
        "The firmware controls the fans and ignores disk temperature. See /var/log/ug-fand.log, fix, then run sh $PERSIST/start.sh."
    exit 0
fi

# Lock FREE = no supervisor: release, then relaunch.
if supervisor_dead; then
    [ -f "$PERSIST/start.sh" ] || exit 0    # uninstalled but this User Script was left behind
    echo "$(date) watchdog: supervisor not running -> release (enable=0) + relaunch" >>"$LOG"
    release_locked
    [ "$?" = 99 ] && exit 0     # a supervisor started meanwhile
    sh "$PERSIST/start.sh" >>"$LOG" 2>&1
    # At most one notification per hour, so a supervisor that dies every minute cannot flood.
    if [ ! -f "$RELAUNCHED" ] || [ $(( $(date +%s) - $(stat -c %Y "$RELAUNCHED") )) -ge 3600 ]; then
        : > "$RELAUNCHED"
        notify warning "ug-fand relaunched" "Its supervisor was not running. If this repeats, check /var/log/ug-fand.log."
    fi
    exit 0
fi

# Supervisor alive: the daemon must keep its status file fresh. A hung daemon still
# holds the lock, so the check above cannot see it.
if [ -f "$STATUS" ]; then
    age=$(( $(date +%s) - $(stat -c %Y "$STATUS") ))
    if [ "$age" -gt "$STALE_S" ]; then
        once stale alert "ug-fand hung" \
            "Its status is ${age}s old: the fans are not following temperature. Run pkill -x ug-fand and the supervisor restarts it in 2 s."
    elif grep -qxF stale "$NOTIFIED" 2>/dev/null; then
        clear_key stale
        notify normal "ug-fand back" "The daemon updates its status again: the fans follow temperature."
    fi
fi

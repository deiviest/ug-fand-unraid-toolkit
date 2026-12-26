#!/bin/bash
# ug-fand-watchdog.sh — second safety net. Run it as an Unraid User Script with a
# custom schedule of "* * * * *" (every minute).
#
# The supervisor is the PRIMARY restarter (~2 s). This catches what it cannot:
#   * the supervisor itself died: hand the fans to the firmware, then relaunch;
#   * the supervisor stopped but could not release the fans: retry every minute;
#   * the daemon hung (alive, status file not updated): restart it, then kill -9,
#     and if it still hangs, stop everything and hand the fans to the firmware.
# It checks the supervisor's LOCK, not `pgrep ug-fand`, so it never fights a live
# supervisor. Every event raises an Unraid notification.
set -u
LOCK=/run/ug-fand.launcher.lock
PERSIST=/boot/config/ug-fand
LOG=/var/log/ug-fand.log
STOP_TOMBSTONE=/run/ug-fand.stopped
RELEASE_PENDING=/run/ug-fand.release-pending
NOTIFIED=/run/ug-fand.notified           # one line per alert already sent (tmpfs; start.sh clears it)
RELAUNCHED=/run/ug-fand.relaunch-notified   # mtime = last "relaunched" alert
STALE_COUNT=/run/ug-fand.stale-count     # consecutive passes with a stale status file
HANGS=/run/ug-fand.hangs                 # epoch of each hang restart (last 30 min)
STATUS=/run/ug-fand/status               # the daemon rewrites it every few seconds
STALE_S=180
NOTIFY=/usr/local/emhttp/webGui/scripts/notify
RELEASE=/usr/local/sbin/ug-fand-release.sh   # rootfs copy made by start.sh
[ -f "$RELEASE" ] || RELEASE="$PERSIST/ug-fand-release.sh"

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
# bring up a daemon while enable=0 is being written. rc 99 = a supervisor took the lock;
# rc 4 = not a non-Pro iDX6011, nothing to release.
# Wait up to 5 s: the supervisor holds the lock for a moment while it winds down.
release_locked() { [ -f "$RELEASE" ] && flock -w 5 -E 99 "$LOCK" sh "$RELEASE" >>"$LOG" 2>&1; }

# Uninstalled, but this User Script was left behind: nothing to watch. (A flash drive
# that dropped out still leaves the rootfs copy of the release script: keep watching.)
[ -f "$PERSIST/start.sh" ] || [ -f "$RELEASE" ] || [ -f "$RELEASE_PENDING" ] || exit 0

# The supervisor stopped but could not hand the fans to the firmware (enable=1 at
# the last duty). Retry every minute until the EC accepts it.
if [ -f "$RELEASE_PENDING" ] && supervisor_dead; then
    release_locked; rc=$?
    if [ "$rc" = 99 ]; then
        exit 0      # a supervisor took the lock: the daemon is back in control
    elif [ "$rc" = 0 ] || [ "$rc" = 4 ]; then
        rm -f "$RELEASE_PENDING"
        clear_key release-failed
        [ "$rc" = 0 ] && notify normal "Fans back on firmware" "The retried release worked: the firmware controls the fans."
    else
        once release-failed alert "Fans stuck" \
            "ug-fand stopped without handing the fans to the firmware; they will not speed up. Retrying every minute. If this persists, power-cycle the NAS."
    fi
fi

# The supervisor STOPPED on purpose (exit 2, the crashloop cap, or a hang we gave
# up on) and left this tombstone: respect it, or we would crashloop once a minute.
# A manual start.sh clears it; /run is tmpfs, so a reboot clears it too.
if [ -f "$STOP_TOMBSTONE" ]; then
    [ -f "$RELEASE_PENDING" ] || once stopped warning "ug-fand stopped" \
        "The firmware controls the fans and ignores disk temperature. See /var/log/ug-fand.log, fix, then run sh $PERSIST/start.sh."
    exit 0
fi

# Lock FREE = no supervisor (and no daemon, which inherits the lock): release, relaunch.
if supervisor_dead; then
    echo "$(date) watchdog: supervisor not running -> release (enable=0) + relaunch" >>"$LOG"
    release_locked; rc=$?
    [ "$rc" = 99 ] && exit 0     # a supervisor started meanwhile
    if [ "$rc" = 4 ]; then       # wrong board: start.sh refuses too, so do not retry every minute
        once wrongboard warning "ug-fand not supported here" "This board is not a non-Pro iDX6011. Remove the ug-fand-watchdog User Script."
        exit 0
    fi
    [ -f "$PERSIST/start.sh" ] || exit 0    # flash drive gone: released, nothing to relaunch from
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
[ -f "$STATUS" ] || exit 0
age=$(( $(date +%s) - $(stat -c %Y "$STATUS") ))
n=$(cat "$STALE_COUNT" 2>/dev/null); case "$n" in ""|*[!0-9]*) n=0 ;; esac
if [ "$age" -le "$STALE_S" ]; then
    if [ "$n" -gt 0 ]; then
        rm -f "$STALE_COUNT"
        clear_key stale
        notify normal "ug-fand back" "The daemon updates its status again: the fans follow temperature."
    fi
    clear_key stopped   # an earlier stop was cleared by start.sh: let the next one alert again
    exit 0
fi

# A daemon that hangs again soon after each restart never stays stale for 3 passes
# in a row. Count hang restarts in the last 30 min: the 3rd one escalates too.
if [ "$n" = 0 ]; then
    now=$(date +%s)
    { awk -v c=$((now - 1800)) '$1 >= c' "$HANGS" 2>/dev/null; echo "$now"; } > "$HANGS.tmp" && mv -f "$HANGS.tmp" "$HANGS"
    [ "$(wc -l < "$HANGS")" -ge 3 ] && n=2
fi
echo $((n + 1)) > "$STALE_COUNT"
case "$n" in
    0)  # first pass: a normal restart (the supervisor relaunches it in 2 s)
        echo "$(date) watchdog: status ${age}s old -> SIGTERM to ug-fand" >>"$LOG"
        pkill -x ug-fand
        once stale alert "ug-fand hung" "Its status was ${age}s old: the fans were not following temperature. Restarted it." ;;
    1)  # still stale a minute later: it did not even exit
        echo "$(date) watchdog: still stale -> SIGKILL to ug-fand" >>"$LOG"
        pkill -9 -x ug-fand ;;
    *)  # restarts do not help: stop everything and hand the fans to the firmware
        echo "$(date) watchdog: still stale after a restart and a kill -> stopping and releasing" >>"$LOG"
        : > "$STOP_TOMBSTONE"
        pkill -f '[u]g-fand-supervisor'; pkill -9 -x ug-fand; sleep 1
        if release_locked; then
            once stopped alert "ug-fand stopped after hanging" "Restarting did not help. The firmware controls the fans. See /var/log/ug-fand.log, then run sh $PERSIST/start.sh."
        else
            : > "$RELEASE_PENDING"
            once release-failed alert "Fans stuck" \
                "ug-fand hung and the fans could not be handed to the firmware. Retrying every minute. If this persists, power-cycle the NAS."
        fi ;;
esac

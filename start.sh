#!/bin/sh
# start.sh — ug-fand launcher for Unraid (call it from /boot/config/go, or re-run it after edits).
# Copies config, binary and release script to the rootfs, then launches a SINGLE
# detached supervisor (ug-fand-supervisor.sh) under an flock, so re-running this
# (by hand or from the watchdog) never starts a second supervisor.
set -u
# Non-Pro iDX6011 only: the release script (the firmware handoff) knows only its
# fan registers. On a Pro, use upstream's own package instead.
case "$(cat /sys/class/dmi/id/product_name 2>/dev/null)" in
    *Pro*)     echo "ug-fand toolkit: this is an iDX6011 Pro; not starting. Use upstream's package."; exit 1 ;;
    *iDX6011*) : ;;
    *)         echo "ug-fand toolkit: not an iDX6011; not starting."; exit 1 ;;
esac
DIR="$(cd "$(dirname "$0")" && pwd)"
LOCK=/run/ug-fand.launcher.lock
LOG=/var/log/ug-fand.log

# Running start.sh means "I want ug-fand running": clear the STOP tombstone the
# supervisor leaves after a deliberate stop. The watchdog respects that
# tombstone, so without this a stopped daemon could not restart until a reboot.
# A status file left from before a long stop would look hung to the watchdog until the new daemon
# writes it: refresh its date so the first pass after this start does not kill the new daemon.
[ -f /run/ug-fand/status ] && touch /run/ug-fand/status
rm -f /run/ug-fand.stopped /run/ug-fand.release-pending /run/ug-fand.notified /run/ug-fand.stale-count /run/ug-fand.hangs

mkdir -p /etc/ug-fand
[ -f "$DIR/config" ] && cp -f "$DIR/config" /etc/ug-fand/config

# Files on /boot have no exec bit (FAT flash drive, or ZFS with internal boot):
# run the binary from a copy on the rootfs. The release script is copied too, so
# the supervisor and the watchdog can still hand the fans back if the flash drops.
case "$DIR" in
    /boot/*) cp -f "$DIR/ug-fand" /usr/local/bin/ug-fand 2>/dev/null && chmod 755 /usr/local/bin/ug-fand ;;
esac
mkdir -p /usr/local/sbin && cp -f "$DIR/ug-fand-release.sh" /usr/local/sbin/ug-fand-release.sh 2>/dev/null

# drivetemp (SATA temps through hwmon) is opt-in: check first that reading it
# does not wake your spun-down HDDs. Create $DIR/use-drivetemp to enable it.
[ -f "$DIR/use-drivetemp" ] && modprobe drivetemp 2>/dev/null

# No supervisor holds the lock, but a ug-fand is running: something started it
# outside this toolkit (upstream's own start.sh, or by hand). Stop it, or two
# daemons would write to the EC.
if flock -n "$LOCK" true 2>/dev/null && pgrep -x ug-fand >/dev/null; then
    echo "$(date) start.sh: stopping a ug-fand that runs without the supervisor" >>"$LOG"
    pkill -x ug-fand; sleep 2; pkill -9 -x ug-fand 2>/dev/null
fi

# Detached, single-instance supervisor. In sh -c '...', $0 is the lock and $1 the
# supervisor path (positional args avoid nested quoting). fd 9 holds the lock for
# the supervisor's whole life; a second launch exits 0 at once.
setsid sh -c 'exec 9>"$0"; flock -n 9 || exit 0; exec sh "$1"' \
    "$LOCK" "$DIR/ug-fand-supervisor.sh" >>"$LOG" 2>&1 &

echo "ug-fand: supervisor launch requested (single instance via $LOCK; log: $LOG)"

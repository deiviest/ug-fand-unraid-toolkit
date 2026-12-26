#!/bin/sh
# start.sh — ug-fand launcher for Unraid (call it from /boot/config/go, or re-run it after edits).
# Copies config + binary to the rootfs, then launches a SINGLE detached
# supervisor (ug-fand-supervisor.sh) under an flock, so re-running this (by hand
# or from the watchdog) never starts a second supervisor.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
LOCK=/run/ug-fand.launcher.lock
LOG=/var/log/ug-fand.log

# Running start.sh means "I want ug-fand running": clear the STOP tombstone the
# supervisor leaves after a deliberate stop. The watchdog respects that
# tombstone, so without this a stopped daemon could not restart until a reboot.
rm -f /run/ug-fand.stopped /run/ug-fand.release-pending /run/ug-fand.notified

mkdir -p /etc/ug-fand
[ -f "$DIR/config" ] && cp -f "$DIR/config" /etc/ug-fand/config

# Files on /boot have no exec bit (FAT flash drive, or ZFS with internal boot):
# run the binary from a copy on the rootfs.
case "$DIR" in
    /boot/*) cp -f "$DIR/ug-fand" /usr/local/bin/ug-fand 2>/dev/null && chmod 755 /usr/local/bin/ug-fand ;;
esac

# drivetemp (SATA temps through hwmon) is opt-in: check first that reading it
# does not wake your spun-down HDDs. Create $DIR/use-drivetemp to enable it.
[ -f "$DIR/use-drivetemp" ] && modprobe drivetemp 2>/dev/null

# Detached, single-instance supervisor. In sh -c '...', $0 is the lock and $1 the
# supervisor path (positional args avoid nested quoting). fd 9 holds the lock for
# the supervisor's whole life; a second launch exits 0 at once.
setsid sh -c 'exec 9>"$0"; flock -n 9 || exit 0; exec sh "$1"' \
    "$LOCK" "$DIR/ug-fand-supervisor.sh" >>"$LOG" 2>&1 &

echo "ug-fand: supervisor launch requested (single instance via $LOCK; log: $LOG)"

#!/bin/sh
# uninstall.sh — remove ug-fand from Unraid and hand the fans back to the firmware.
# Deletes the whole /boot/config/ug-fand directory (binary, scripts AND config):
# copy your config somewhere first if you want to keep it.
# It aborts before deleting anything if the fans could not be released, so the
# tools to retry stay in place.
set -u
[ "$(id -u)" = "0" ] || { echo "run as root"; exit 1; }
GO=/boot/config/go
PERSIST=/boot/config/ug-fand
LOG=/var/log/ug-fand.log
LOCK=/run/ug-fand.launcher.lock
RELEASE=/usr/local/sbin/ug-fand-release.sh
[ -f "$RELEASE" ] || RELEASE="$PERSIST/ug-fand-release.sh"

# 1) stop supervisor + daemon. The tombstone goes FIRST and stays: the watchdog
#    respects it, so it cannot relaunch the daemon while we work. [u] keeps
#    pkill -f from matching its own shell.
: > /run/ug-fand.stopped
pkill -f '[u]g-fand-supervisor' 2>/dev/null
pkill -x ug-fand 2>/dev/null
# Wait for the daemon to really exit: its clean exit writes 70% with enable=1,
# and that must land BEFORE our release, not after it.
_w=0
while pgrep -x ug-fand >/dev/null && [ "$_w" -lt 10 ]; do sleep 1; _w=$((_w + 1)); done
pgrep -x ug-fand >/dev/null && { pkill -9 -x ug-fand; sleep 1; }
if pgrep -x ug-fand >/dev/null; then
    echo "ABORT: ug-fand is still running after SIGKILL. Nothing removed. Power-cycle the NAS."
    exit 1
fi

# Hold the launcher lock from here on, so nothing can start a supervisor.
exec 8>"$LOCK"
if ! flock -w 10 8; then
    : > /run/ug-fand.release-pending   # the fans may be at 70% with enable=1: let the watchdog release them
    echo "ABORT: launcher lock busy. Nothing removed; re-run in a minute."; exit 1
fi

# 2) hand the fans to the firmware (enable=0), with retries
_ok=1; _t=0
while [ "$_t" -lt 5 ]; do
    sh "$RELEASE" >>"$LOG" 2>&1; _rc=$?
    { [ "$_rc" = 0 ] || [ "$_rc" = 4 ]; } && { _ok=0; break; }
    _t=$((_t + 1)); sleep 1
done
if [ "$_ok" != 0 ]; then
    : > /run/ug-fand.release-pending   # the watchdog keeps retrying (it is still installed)
    echo "ABORT: could not hand the fans to the firmware (see $LOG). Nothing removed."
    echo "       The watchdog retries every minute; power-cycle the NAS if it keeps failing, then re-run this."
    exit 1
fi
rm -f /run/ug-fand.release-pending /run/ug-fand.notified /run/ug-fand.stale-count /run/ug-fand.hangs

# 3) remove the go-hook block: exactly one begin and one end marker, begin before
#    end, a dated backup that must succeed, and a non-empty result.
if [ -f "$GO" ]; then
    bl=$(grep -n '^# >>> ug-fand >>>' "$GO" | cut -d: -f1)
    el=$(grep -n '^# <<< ug-fand <<<' "$GO" | cut -d: -f1)
    nb=$(printf '%s\n' "$bl" | grep -c .); ne=$(printf '%s\n' "$el" | grep -c .)
    if [ "$nb" = 1 ] && [ "$ne" = 1 ] && [ "$bl" -lt "$el" ]; then
        bak="$GO.bak-ugfand-$(date +%Y%m%d-%H%M%S)"
        if cp -f "$GO" "$bak" && sed "${bl},${el}d" "$GO" > "$GO.tmp" && [ -s "$GO.tmp" ]; then
            mv "$GO.tmp" "$GO"
            echo "Removed the ug-fand block from $GO (backup: $bak)."
        else
            rm -f "$GO.tmp"
            echo "WARN: could not rewrite $GO safely; left it untouched. Remove the ug-fand block by hand."
        fi
    else
        echo "WARN: expected one ug-fand begin marker before one end marker in $GO (found begin=$nb end=$ne)."
        echo "      Not touching $GO automatically: remove the ug-fand block by hand."
    fi
fi

# 4) remove files
rm -f /usr/local/bin/ug-fand /usr/local/sbin/ug-fand-release.sh
rm -rf "$PERSIST"
echo "Done. Also delete the 'ug-fand-watchdog' User Script in the GUI."
echo "Reboot to confirm ug-fand does NOT start and the firmware controls the fans."

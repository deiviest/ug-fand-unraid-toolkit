#!/bin/sh
# uninstall.sh — remove ug-fand from Unraid and hand fans back to firmware.
# Safe go-file edit: backs up /boot/config/go first and only deletes the marker
# block if EXACTLY one >>>/<<< pair is present (a half-installed single marker
# would make a range-delete wipe the rest of go — guarded against here).
set -u
[ "$(id -u)" = "0" ] || { echo "run as root"; exit 1; }
GO=/boot/config/go
PERSIST=/boot/config/ug-fand
LOG=/var/log/ug-fand.log

# 1) stop supervisor + daemon, then hand fans to firmware (enable=0)
#    Tombstone FIRST and kept: the 1-min watchdog respects it, so it cannot relaunch the daemon
#    between the pkill and the rm -rf below. [u] keeps pkill -f from matching its own shell.
: > /run/ug-fand.stopped
pkill -f '[u]g-fand-supervisor' 2>/dev/null
pkill -x ug-fand 2>/dev/null
sleep 1
# [ -f ] not [ -x ]: release.sh on /boot has no exec bit but is run with `sh`.
# An [ -x ] guard would skip the release and leave fans at enable=1 until reboot.
if [ -f "$PERSIST/ug-fand-release.sh" ] && sh "$PERSIST/ug-fand-release.sh" >>"$LOG" 2>&1; then
    rm -f /run/ug-fand.release-pending /run/ug-fand.notified
else
    : > /run/ug-fand.release-pending    # the watchdog (if still installed) keeps retrying
    echo "WARN: could not hand the fans to the firmware (see $LOG). POWER-CYCLE the NAS after this."
fi

# 2) remove the go-hook block (backup + require exactly one marker pair)
if [ -f "$GO" ]; then
    b=$(grep -c '^# >>> ug-fand >>>' "$GO" 2>/dev/null); b=${b:-0}
    e=$(grep -c '^# <<< ug-fand <<<' "$GO" 2>/dev/null); e=${e:-0}
    if [ "$b" = "1" ] && [ "$e" = "1" ]; then
        cp -f "$GO" "$GO.bak-ugfand"
        sed '/^# >>> ug-fand >>>/,/^# <<< ug-fand <<</d' "$GO.bak-ugfand" > "$GO.tmp" && mv "$GO.tmp" "$GO"
        echo "Removed ug-fand block from $GO (backup kept: $GO.bak-ugfand)."
    else
        echo "WARN: expected exactly one ug-fand marker pair in $GO (found begin=$b end=$e)."
        echo "      Not touching $GO automatically — edit it by hand to remove the ug-fand block."
    fi
fi

# 3) remove files
rm -f /usr/local/bin/ug-fand
rm -rf "$PERSIST"
echo "Done. Also delete the 'ug-fand-watchdog' User Script in the GUI."
echo "Reboot to confirm ug-fand does NOT start and the firmware controls the fans."

#!/bin/sh
# ug-fand-release.sh — hand the 2 NON-PRO system fans back to the EC's firmware
# auto-mode by writing enable=0 to 0x9C/0x9D/0x9E/0x9F. This is the ONLY thing
# that returns control to firmware (ug-fand's own clean exit leaves 70% with
# enable=1, which is NOT auto). Use for rollback and in the watchdog gap.
#
# NON-PRO ONLY (regs 0x9C-0x9F). Do NOT run on an iDX6011 *Pro* (its fans are
# 0xB0-0xB7; this would leave them enabled). A power-cycle ALSO restores firmware
# auto and is the guaranteed fallback (until the go-file starts ug-fand again).
#
# IMPORTANT: the REAL guarantee against a write-collision is to KILL ug-fand
# FIRST (callers do: rollback/uninstall pkill, watchdog only runs when the
# supervisor lock is free). The /run/ug-ec.lock taken below is the SAME lock the
# daemon uses, but the daemon only holds it microseconds PER TRANSACTION — so it
# is NOT a reliable mutex against a live daemon, only belt-and-suspenders for the
# atomicity of this script's own writes. Always kill ug-fand before relying on this.
set -u
[ "$(id -u)" = "0" ] || { echo "run as root"; exit 1; }
[ -e /dev/port ]      || { echo "/dev/port missing — cannot write EC ports"; exit 1; }

pw() { printf "$(printf '\\x%02x' "$2")" | dd of=/dev/port bs=1 count=1 seek="$1" conv=notrunc 2>/dev/null; }
pr() { dd if=/dev/port bs=1 count=1 skip="$1" 2>/dev/null | od -An -tu1 | tr -d ' '; }
EC_SC=$((0x66)); EC_DATA=$((0x62))
ecw()   { _m=$1; _w=$2; for _i in $(seq 1 300); do _s=$(pr $EC_SC); [ $((( _s & _m ) != 0)) -eq "$_w" ] && return 0; done; return 1; }
ec_wr() { ecw 2 0 || return 1; pw $EC_SC 0x81; ecw 2 0 || return 1; pw $EC_DATA "$1"; ecw 2 0 || return 1; pw $EC_DATA "$2"; }
ec_rd() { ecw 2 0 || { echo -1; return; }; pw $EC_SC 0x80; ecw 2 0 || { echo -1; return; }; pw $EC_DATA "$1"; ecw 1 1 || { echo -1; return; }; pr $EC_DATA; }

exec 9>/run/ug-ec.lock
if ! flock -n 9; then
    echo "EC lock held (ug-fand still running?) — kill ug-fand first, then re-run."; exit 3
fi

if ec_wr 0x9C 0 && ec_wr 0x9D 0 && ec_wr 0x9E 0 && ec_wr 0x9F 0; then
    _a=$(ec_rd 0x9C); _b=$(ec_rd 0x9E)
    if [ "$_a" = "0" ] && [ "$_b" = "0" ]; then
        echo "released: non-Pro system fans -> firmware auto (enable=0, readback 0x9C=$_a 0x9E=$_b)."
    else
        echo "release NOT confirmed: readback 0x9C=$_a 0x9E=$_b (both must be 0) — retry, or power-cycle the NAS."; exit 2
    fi
else
    echo "EC handshake FAILED while writing enable=0 — power-cycle the NAS to restore firmware auto."; exit 2
fi

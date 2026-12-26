#!/bin/sh
# ug-fand-release.sh — hand the 2 system fans of a NON-PRO iDX6011 back to the
# EC firmware's auto mode by writing enable=0 (and duty 0) to 0x9C/0x9D/0x9E/0x9F,
# then reading 0x9C and 0x9E back. This is the ONLY thing that returns control to
# the firmware: ug-fand's own clean exit leaves 70% with enable=1, which is NOT auto.
#
# NON-PRO ONLY. It checks DMI and refuses (exit 4, nothing written) on any other
# board, including the iDX6011 Pro, whose fans are at 0xB0-0xB7. A power cycle
# also restores firmware auto, until /boot/config/go starts ug-fand again.
#
# The real guarantee against a write collision is to KILL ug-fand FIRST (every
# caller does). /run/ug-ec.lock is the lock the daemon takes, but only for each
# EC transaction, so it is not a reliable mutex against a live daemon: it only
# keeps this script's own writes from interleaving with another EC user.
#
# Exit codes: 0 released and confirmed · 1 not root / no /dev/port · 2 EC
# handshake or readback failed (retry, or power-cycle) · 3 EC lock busy · 4 not a
# non-Pro iDX6011, nothing written.
set -u
[ "$(id -u)" = "0" ] || { echo "run as root"; exit 1; }

# Only the board these registers were verified on: DMI product_name contains
# iDX6011 and not Pro (ug-fand itself accepts any iDX6011 and picks Pro or non-Pro).
board=$(cat /sys/class/dmi/id/product_name 2>/dev/null)
case "$board" in
    *Pro*)               echo "refusing: '$board' is a Pro (fans at 0xB0-0xB7); nothing written"; exit 4 ;;
    *iDX6011*)           : ;;
    *)                   echo "refusing: '$board' is not a non-Pro iDX6011; nothing written"; exit 4 ;;
esac
[ -e /dev/port ]      || { echo "/dev/port missing — cannot write EC ports"; exit 1; }

# Byte I/O on /dev/port. The octal escape keeps this correct in any POSIX sh:
# a \x escape is a bash extension, and dash would write the literal text instead.
pw() { printf "\\$(printf '%03o' "$2")" | dd of=/dev/port bs=1 count=1 seek="$1" conv=notrunc 2>/dev/null; }
pr() { dd if=/dev/port bs=1 count=1 skip="$1" 2>/dev/null | od -An -tu1 | tr -d ' '; }
EC_SC=$((0x66)); EC_DATA=$((0x62))
ecw()   { _m=$1; _w=$2; for _i in $(seq 1 300); do _s=$(pr $EC_SC); [ $((( _s & _m ) != 0)) -eq "$_w" ] && return 0; done; return 1; }
ec_wr() { ecw 2 0 || return 1; pw $EC_SC 0x81; ecw 2 0 || return 1; pw $EC_DATA "$1"; ecw 2 0 || return 1; pw $EC_DATA "$2"; }
ec_rd() { ecw 2 0 || { echo -1; return; }; pw $EC_SC 0x80; ecw 2 0 || { echo -1; return; }; pw $EC_DATA "$1"; ecw 1 1 || { echo -1; return; }; pr $EC_DATA; }

# Wait up to 5 s: another EC user (ug-fand-mon.sh, a LED plugin) may hold the lock
# for a moment, and that is no reason to fail a release.
exec 9>/run/ug-ec.lock
if ! flock -w 5 9; then
    echo "EC lock still held after 5 s (ug-fand running?) — kill ug-fand first, then re-run."; exit 3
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
